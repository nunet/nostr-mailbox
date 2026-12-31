#!/usr/bin/env bash
# tests/envelope.sh -- MAILBOX_ENVELOPE=1: a letter says what it answers, which kind of
# answer it expects and when it is over, the same letter counts once, one that nobody took
# is kept, and of its ACKs the highest number counts. Real relays.
#
#   GATED_RELAY=<nostr-relay>/relay/gated_relay.py [RELAY_PYTHON=python3] tests/envelope.sh [PART ...]
#
# Its parts need nothing of each other: each has relays and mailboxes of its own, and four
# run side by side. PART: off, story, refused, once, names, order, kept, killed, no, acks;
# without one, all.
# SKIPS (exit 0, and says so) without GATED_RELAY, as two-relays.sh does.
#
# Two relays, `one` and `two`. a, b and c know both but use one at a time (`via`), so a
# test can say which of two letters arrives first. The relays do not know NIP-40: they
# go on handing out a letter that is over, and the mailbox has to see to it.
set -uo pipefail

[[ -n "${GATED_RELAY:-}" ]] || { echo "SKIPPED: set GATED_RELAY to nostr-relay's relay/gated_relay.py"; exit 0; }
here="$(cd "$(dirname "$0")" && pwd)"
MAILBOX="$here/../mailbox"
BEFORE="${MAILBOX_BEFORE:-}"    # the mailbox before the envelope, to compare with; else from git
PY="${RELAY_PYTHON:-python3}"
P1="${RELAY_TEST_PORT:-17480}"; P2=$((P1 + 1))     # a run of several parts takes two for each

if [[ $# -ne 1 ]]; then
    (( $# )) || set -- off story refused once names order kept killed no acks
    out="$(mktemp -d)"; trap 'rm -rf "$out"' EXIT
    n=0; rc=0; declare -A PID
    for part; do
        while (( $(jobs -rp | wc -l) >= 4 )); do sleep 0.1; done
        RELAY_TEST_PORT=$((P1 + 2 * n)) bash "$0" "$part" > "$out/$part" 2>&1 & PID[$part]=$!; n=$((n + 1))
    done
    for part; do wait "${PID[$part]}" || rc=1; echo "--- $part"; cat "$out/$part"; done
    (( rc )) && echo "NOT ALL GOOD" || echo "all parts good"
    exit "$rc"
fi
[[ "$1" =~ ^(off|story|refused|once|names|order|kept|killed|no|acks)$ ]] || { echo "no part $1"; exit 2; }
ONE="ws://127.0.0.1:$P1"; TWO="ws://127.0.0.1:$P2"
T="$(mktemp -d)"
export HOME="$T/home"; mkdir -p "$HOME"   # nak keeps state in ~/.config/nak
PIDS=()
cleanup() { (( ${#PIDS[@]} )) && kill "${PIDS[@]}" 2>/dev/null; rm -rf "$T"; }
trap cleanup EXIT

if [[ -z "$BEFORE" ]]; then
    BEFORE="$T/before"
    git -C "$here/.." show 08f7533:mailbox > "$BEFORE" 2>/dev/null && chmod +x "$BEFORE" \
        || { echo "the mailbox at 08f7533 is not in this checkout: set MAILBOX_BEFORE to a copy of it"; exit 1; }
fi

declare -A K P
for n in a b c; do K[$n]="$(nak key generate)"; P[$n]="$(printf %s "${K[$n]}" | nak key public)"; done

relay() { # <name> <port>
    printf '[network]\naddress = "127.0.0.1"\nport = %s\n[gate]\nrelay_urls = ["ws://127.0.0.1:%s"]\n[authorization]\npubkey_whitelist = [%s]\n' \
        "$2" "$2" "$(printf '"%s",' "${P[@]}")" > "$T/$1.toml"
    RELAY_CONFIG="$T/$1.toml" RELAY_DB="$T/$1.sqlite3" "$PY" -I "$GATED_RELAY" > "$T/$1.log" 2>&1 &
    local pid=$!; PIDS+=( "$pid" )
    for _ in $(seq 50); do curl -sf "http://127.0.0.1:$2/health" >/dev/null && break; sleep 0.1; done
    # Up AND ours: a stale relay on the port would answer for a dead one.
    curl -sf "http://127.0.0.1:$2/health" >/dev/null && kill -0 "$pid" 2>/dev/null \
        || { echo "relay $1 did not start (port $2 taken?):"; cat "$T/$1.log"; exit 1; }
}
relay one "$P1"; relay two "$P2"

for n in a b c; do
    mkdir -p "$T/$n/tools/nostr-mailbox" "$T/$n/harness"
    echo "AVATAR_NAME=$n" > "$T/$n/harness/config"
    jq -n --arg a "${P[a]}" --arg b "${P[b]}" --arg c "${P[c]}" \
        '{a: {npub: "npub-a", pubkey_hex: $a}, b: {npub: "npub-b", pubkey_hex: $b}, c: {npub: "npub-c", pubkey_hex: $c}}' \
        > "$T/$n/tools/nostr-mailbox/registry.json"
done

via="$ONE"; envelope=1; program="$MAILBOX"
mb() { local n="$1"; shift   # <who> <mailbox arguments>
    AVATAR_ROOT="$T/$n" NOSTR_MAILBOX_NSEC="${K[$n]}" NOSTR_MAILBOX_RELAY="$via" MAILBOX_ENVELOPE="$envelope" "$program" "$@" 2>&1; }
sent() { sed -n 's/.*sent to [a-c]  (\([0-9a-f]\{64\}\)).*/\1/p' <<<"$1"; }   # what send said -> the id
raw() { local n ev   # <id> <relay>: as it lies there. nak can miss the relay's sign-in and then shows nothing: so nothing is asked three times
    for n in 1 2 3; do ev="$(NOSTR_SECRET_KEY="${K[b]}" timeout 15 nak req --auth -k 3838 -i "$1" "$2" </dev/null 2>/dev/null | head -1)"
        [[ -z "$ev" ]] || { printf '%s\n' "$ev"; return; }; done; }
tags() { jq -c "[.tags[] | select(.[0] == \"$2\")]" <<<"$1"; }                # <event> <name>
file() { find "$T/$1/mail/$2" -type f -name "*.$3.*" 2>/dev/null | head -1; } # <who> <"."|.Sent> <id>
top() { sed '/^$/q' "$1"; }                                                    # a file's headers
has() { grep -qxF -- "$2" <<<"$(top "$1")"; }                                       # <file> <whole line>

fails=0
check() { if (( $2 )); then printf '  FAIL  %s\n' "$1"; fails=$((fails+1)); else printf '  ok    %s\n' "$1"; fi; }
is() { [[ "$2" == "$3" ]]; local rc=$?; check "$1" "$rc"; (( rc )) && printf '          it is: %s\n          not:   %s\n' "${2:0:400}" "${3:0:400}"; return 0; }
echo ""

# --- off: as before ------------------------------------------------------------------------
part_off() {
envelope=""
opened() { nak_plain="$(NOSTR_SECRET_KEY="${K[b]}" nak decrypt -p "${P[a]}" "$(jq -r .content <<<"$1")" </dev/null)"; jq -c 'keys' <<<"$nak_plain"; }
bare() { jq -c '[.tags[] | map(if test("^[0-9a-f]{64}$") then "HEX" else . end)]'; }     # its tags without the ids
form() { # <id, by a to b> -> its tags, what is sealed, its headers' names on both sides, its subject, its ack's tags
    local ev ack; ev="$(raw "$1" "$ONE")"
    echo "letter $(bare <<<"$ev")"; opened "$ev"
    top "$(file a .Sent "$1")" | cut -d: -f1; top "$(file b . "$1")" | cut -d: -f1; top "$(file b . "$1")" | grep '^Subject:'
    for _ in 1 2 3; do    # now and then nak does not sign in
        ack="$(NOSTR_SECRET_KEY="${K[a]}" timeout 15 nak req --auth -k 7 --tag "e=$1" "$ONE" </dev/null 2>/dev/null)"; [[ -n "$ack" ]] && break; done
    echo "ack $(bare <<<"$ack")"; }
story() { # with the program and the switch as they are: a letter, an answer to an answer
    local first answer
    first="$(sent "$(mb a send b --subject "" "text")")"; mb b fetch >/dev/null
    answer="$(sent "$(mb b reply "$first" "text")")"; mb a fetch >/dev/null
    answer="$(sent "$(mb a reply "$answer" "text")")"; mb b fetch >/dev/null
    form "$first"; form "$answer"; }
program="$BEFORE"; was="$(story)"
program="$MAILBOX"; envelope=1      # its end counts from the start of send: where nak is slow, 4 s are over before it is out
for n in 4 8 16 32; do over="$(sent "$(mb a send b --exp "$n" "soon over")")"; [[ -z "$over" ]] || break; done; envelope=""
end="$(top "$(file a .Sent "$over")" | sed -n 's/^X-Mailbox-Exp: //p')"
until (( $(date +%s) >= ${end:-0} )); do sleep 0.1; done
now="$(story)"
check "off: the story is there to compare"                    "$([[ "$(grep -c '^letter \[\["p","HEX"\]' <<<"$was")" == 2 && "$(grep -c '^ack \[\[' <<<"$was")" == 2 && "$(grep -c '^Subject: ' <<<"$was")" == 2 ]]; echo $?)"
is    "off: tags, sealed fields, headers, subject, ack are as before" "$now" "$was"
check "off: a letter that is over is handed over, as before"  "$([[ -n "$end" && -n "$(file b . "$over")" ]]; echo $?)"
for word in --cont --exp --first; do
    is "off: $word is no word, as before"                     "$(mb a send b --subject s "$word" X text)" "$(program="$BEFORE" mb a send b --subject s "$word" X text)"
done
is    "off: a type without a team is refused, as before"      "$(mb a send b --subject s --type TASK text)" "$(program="$BEFORE" mb a send b --subject s --type TASK text)"
old="$(sent "$(mb a send b --subject "of one that has it off" "text")")"
envelope=1
answer="$(sent "$(mb b reply "$over" "text")")"      # b took it while it was off: its archive names no story
is    "on: an answer to one from before names it as the root" "$(tags "$(raw "$answer" "$ONE")" e)" "[[\"e\",\"$over\",\"\",\"root\"]]"
out="$(mb b fetch)"
check "on: a letter without an end is refused"                "$(grep -q "REJECTED ${old:0:8}: its envelope is not in order" <<<"$out" && [[ -z "$(file b . "$old")" ]]; echo $?)"
}

# --- a story of three letters -----------------------------------------------------------------
part_story() {
before="$(date +%s)"
question="$(sent "$(mb a send b --type TASK --cont ANSWER --exp 5000 '{"do": "count"}')")"
after="$(date +%s)"
check "TASK goes out without a team and without a subject"    "$([[ -n "$question" ]]; echo $?)"
ev="$(raw "$question" "$ONE")"
is    "a first letter points to nothing"                      "$(tags "$ev" e)" "[]"
end="$(jq -r '[.tags[] | select(.[0] == "expiration") | .[1]] | join(" ")' <<<"$ev")"
check "its end is --exp from now"                             "$([[ "$end" =~ ^[0-9]+$ ]] && (( end >= before + 5000 && end <= after + 5000 )); echo $?)"
check "its kind and the answer's kind are not in the clear"   "$([[ -n "$ev" ]] && ! grep -qE 'TASK|ANSWER' <<<"$ev"; echo $?)"
mb b fetch >/dev/null
for side in "a .Sent" "b ."; do
    read -r who folder <<<"$side"; f="$(file "$who" "$folder" "$question")"
    check "$who's archive: kind, answer's kind, trace, end"   "$(has "$f" "X-Mailbox-Type: TASK" && has "$f" "X-Mailbox-Cont: ANSWER" && has "$f" "X-Mailbox-Trace: $question" && has "$f" "X-Mailbox-Exp: $end"; echo $?)"
done
out="$(mb b reply "$question" --type ANSWER '{"n": 3}')"; answer="$(sent "$out")"
is    "an answer to the first letter: one tag, its root"      "$(tags "$(raw "$answer" "$ONE")" e)" "[[\"e\",\"$question\",\"\",\"root\"]]"
ev="$(raw "$answer" "$ONE")"; end="$(jq -r '.tags[] | select(.[0] == "expiration") | .[1]' <<<"$ev")"
is    "without --exp its end is MAILBOX_EXP from now"         "$(( (end - $(jq .created_at <<<"$ev") + 30) / 604800 ))" "1"
is    "no subject: the answer has none either"                "$(top "$(file b .Sent "$answer")" | grep '^Subject:')" "Subject: "
mb a fetch >/dev/null
f="$(file a . "$answer")"
check "a's archive: what it answers and the story"            "$(has "$f" "In-Reply-To: <$question@nostr>" && has "$f" "X-Mailbox-Trace: $question"; echo $?)"
thanks="$(sent "$(mb a reply "$answer" thanks)")"
is    "an answer to the answer: both tags, reply first"       "$(tags "$(raw "$thanks" "$ONE")" e)" "[[\"e\",\"$answer\",\"\",\"reply\"],[\"e\",\"$question\",\"\",\"root\"]]"
mb b fetch >/dev/null
f="$(file b . "$thanks")"
check "b's archive: what it answers and the story"            "$(has "$f" "In-Reply-To: <$answer@nostr>" && has "$f" "X-Mailbox-Trace: $question"; echo $?)"

# --- an answer sent anew stands where the first one stood ----------------------------------------
again="$(sent "$(mb a send b --first "$thanks" thanks)")"
is    "a deeper letter sent anew has the same two tags"       "$(tags "$(raw "$again" "$ONE")" e)" "$(tags "$(raw "$thanks" "$ONE")" e)"
mb b fetch >/dev/null

}

# --- words that are refused -------------------------------------------------------------------
part_refused() {
no() { local out n; n="$(find "$T/a/mail/.Sent" -type f | wc -l)"; out="$(mb a send b "${@:2}" text)"   # <what is said> <arguments>
    grep -qF -- "$1" <<<"$out" && [[ "$(find "$T/a/mail/.Sent" -type f | wc -l)" == "$n" ]]; echo $?; }
came="$(sent "$(mb b send a "to a")")"; mb a fetch >/dev/null
check "a kind in small letters is refused"                    "$(no 'a type is a name in capitals' --type task)"
check "an answer's kind in small letters too"                 "$(no '--cont is a name in capitals' --cont answer)"
check "--exp 0 is refused"                                    "$(no '--exp is a number of seconds' --exp 0)"
check "an answer to a letter that never came is refused"      "$(no 'among those you received' --reply "$(printf 'ab%.0s' {1..32})")"
check "sending anew what was never sent is refused"           "$(no 'among those you sent' --first "$came")"
toc="$(sent "$(mb a send c "to c")")"
check "sending anew to somebody else is refused"              "$(no 'did not go to b' --first "$toc")"

# --- a letter whose time is over ---------------------------------------------------------------
for n in 1 4 16; do     # on a busy machine the end can come before the letter is sent, and then it is refused
    short="$(sent "$(mb a send b --exp "$n" "soon over")")"; [[ -z "$short" ]] || break
done
end="$(jq -r '.tags[] | select(.[0] == "expiration") | .[1]' <<<"$(raw "$short" "$ONE")")"
until (( $(date +%s) >= ${end:-0} )); do sleep 0.1; done
check "the relay still hands out a letter that is over"       "$([[ -n "$(raw "$short" "$ONE")" ]]; echo $?)"
out="$(mb b fetch)"
check "over its time: not handed over, and it is counted"     "$(grep -q 'claimed 0 new.*, 1 over their time' <<<"$out" && [[ -z "$(file b . "$short")" ]]; echo $?)"
mb a fetch >/dev/null
check "  and no ack for it"                                   "$([[ -z "$(find "$T/a/mail/.Acks/cur" -name "*.ack-$short-*")" ]]; echo $?)"

}

# --- the same letter once, whichever comes first -------------------------------------------------
part_once() {
via="$TWO"; first="$(sent "$(mb a send b --cont ANSWER "q1")")"          # waits on `two`, b does not see it yet
via="$ONE"; again="$(sent "$(mb a send b --cont ANSWER --first "$first" "q1")")"
third="$(sent "$(mb a send b --cont ANSWER --first "$again" "q1")")"      # named by the second: the name is the first one's
check "sent anew: other ids"                                  "$([[ -n "$first" && -n "$again" && -n "$third" && "$first" != "$again" && "$again" != "$third" ]]; echo $?)"
check "the first one's id is not in the clear"                "$(ev="$(raw "$again" "$ONE")"; [[ -n "$ev" ]] && ! grep -q "$first" <<<"$ev"; echo $?)"
check "a's archive: the name, and the story is its own"       "$(f="$(file a .Sent "$third")"; has "$f" "X-Mailbox-First: $first" && has "$f" "X-Mailbox-Trace: $first"; echo $?)"
out="$(mb b fetch)"
check "two sent anew, the first never came: once"             "$(grep -q 'claimed 1 new, skipped 1 already held' <<<"$out"; echo $?)"
got="$again"; [[ -n "$(file b . "$got")" ]] || got="$third"
check "b's archive: the name"                                 "$(has "$(file b . "$got")" "X-Mailbox-First: $first"; echo $?)"
via="$TWO"; out="$(mb b fetch)"
check "then the first one: not again"                         "$(grep -q 'claimed 0 new, skipped 1 already held' <<<"$out"; echo $?)"
via="$ONE"; mb b read "$got" >/dev/null; answer="$(sent "$(mb b reply "$got" "a1")")"
is    "an answer to one sent anew names the first one"        "$(tags "$(raw "$answer" "$ONE")" e)" "[[\"e\",\"$first\",\"\",\"root\"]]"
mb a fetch >/dev/null
check "its acks name the first one"                           "$([[ -n "$(find "$T/a/mail/.Acks/cur" -name "*.ack-$first-arrived-1.*")" && -n "$(find "$T/a/mail/.Acks/cur" -name "*.ack-$first-read-2.*")" ]]; echo $?)"
check "a's list says read for the one sent anew"              "$(grep -qE "^  read +${third:0:8} " <<<"$(mb a list --all)"; echo $?)"
later="$(sent "$(mb a send b --first "$first" "q1")")"; out="$(mb b fetch)"
check "the first one held, one sent anew comes: not again"    "$([[ -n "$later" ]] && grep -q 'claimed 0 new, skipped' <<<"$out" && [[ -z "$(file b . "$later")" ]]; echo $?)"
for n in 1 2 3; do ack="$(NOSTR_SECRET_KEY="${K[a]}" timeout 15 nak req --auth -k 7 --tag "p=${P[a]}" "$ONE" </dev/null 2>/dev/null)"; [[ -z "$ack" ]] || break; done
check "each ack has an end, a day from now"                   "$([[ -n "$ack" ]] && jq -se 'map(select(any(.tags[]; .[0] == "e" and .[1] == "'"$first"'"))) | length > 0 and all(.[]; . as $e | [.tags[] | select(.[0] == "expiration") | .[1] | tonumber - $e.created_at] | length == 1 and .[0] >= 86370 and .[0] <= 86430)' >/dev/null <<<"$ack"; echo $?)"

}

# --- names are each sender's own -------------------------------------------------------------------
part_names() {
via="$TWO"; theirs="$(sent "$(mb a send b "a's letter")")"               # not seen by b yet
cp "$(file a .Sent "$theirs")" "$T/c/mail/.Sent/cur/" 2>/dev/null || { mkdir -p "$T/c/mail/.Sent/cur"; cp "$(file a .Sent "$theirs")" "$T/c/mail/.Sent/cur/"; }
via="$ONE"; forged="$(sent "$(mb c send b --first "$theirs" "c's letter, named as a's")")"
text="$(sent "$(mb a send b "X-Mailbox-First: $theirs")")"                # a line of the text that looks like the header
out="$(mb b fetch)"
check "c's letter under the name of a's, and a's text"        "$([[ -n "$forged" && -n "$text" ]] && grep -q 'claimed 2 new' <<<"$out"; echo $?)"
via="$TWO"; out="$(mb b fetch)"
check "a's letter still arrives"                              "$(grep -q 'claimed 1 new' <<<"$out" && [[ -n "$(file b . "$theirs")" ]]; echo $?)"
via="$ONE"; answer="$(sent "$(mb b reply "$text" "to the text")")"
is    "a line of the text is no header"                       "$(tags "$(raw "$answer" "$ONE")" e)" "[[\"e\",\"$text\",\"\",\"root\"]]"

}

# --- an envelope that is not in order ----------------------------------------------------------------
part_order() {
question="$(printf 'ef%.0s' {1..32})"; theirs="$(printf '12%.0s' {1..32})"
END="$(( $(date +%s) + 5000 ))"
local what=() ids=() i id out
bad() { # <what> <sealed json> <nak's tag arguments ...>: made with a's key, straight to the relay
    local ev; ev="$(NOSTR_SECRET_KEY="${K[a]}" nak event -k 3838 --tag "p=${P[b]}" --tag encrypted=nip44 "${@:3}" \
        -c "$(NOSTR_SECRET_KEY="${K[a]}" nak encrypt -p "${P[b]}" "$2" </dev/null)" </dev/null)"
    what+=( "$1" ); ids+=( "$(jq -r .id <<<"$ev")" )
    printf '%s' "$ev" | NOSTR_SECRET_KEY="${K[a]}" nak event --auth "$ONE" >/dev/null 2>&1; }
s='"subject": "", "body": "x"'
bad "in order: made by hand"                 "{$s, \"type\": \"TASK\", \"cont\": \"ANSWER\", \"first\": \"$(printf 'cd%.0s' {1..32})\"}" --tag "expiration=$END" --tag "e=$question;;reply" --tag "e=$question;;root"
bad "two ends"                               "{$s}" --tag "expiration=$END" --tag "expiration=$((END + 1))"
bad "an end that is no number"               "{$s}" --tag "expiration=soon"
bad "a kind with a line's end behind it"     "{$s, \"type\": \"TASK\\n\"}" --tag "expiration=$END"
bad "an answer's kind that is no text"       "{$s, \"cont\": [\"ANSWER\"]}" --tag "expiration=$END"
bad "a first that is no id"                  "{$s, \"first\": \"$theirs\\nX-Mailbox-Type: STOP\"}" --tag "expiration=$END"
bad "what it answers without a root"         "{$s}" --tag "expiration=$END" --tag "e=$question;;reply"
bad "the root before what it answers"        "{$s}" --tag "expiration=$END" --tag "e=$question;;root" --tag "e=$question;;reply"
bad "what it answers is no id"               "{$s}" --tag "expiration=$END" --tag "e=abc;;root"
bad "in order: clear cont and first do not count" "{$s}" --tag "expiration=$END" --tag "cont=no" --tag "first=no"
out="$(mb b fetch)"        # a letter that never reached the relay is neither held nor refused by its id: its row fails
for i in "${!ids[@]}"; do id="${ids[$i]}"
    if [[ "${what[$i]}" == "in order:"* ]]; then check "${what[$i]}" "$([[ -n "$(file b . "$id")" ]]; echo $?)"
    else check "refused: ${what[$i]}" "$(grep -q "REJECTED ${id:0:8}: its envelope is not in order" <<<"$out" && [[ -z "$(file b . "$id")" ]]; echo $?)"; fi
done
}

# --- the outbox -----------------------------------------------------------------------------------------
NOBODY="ws://127.0.0.1:1"
waiting() { find "$T/$1/mail/.Outbox" -type f 2>/dev/null; }                      # <who> -> what is in the outbox
archived() { find "$T/$1/mail/.Sent" -type f 2>/dev/null | wc -l; }               # <who>
kept() { sed -n 's/.*letter to [a-c]  (\([0-9a-f]\{64\}\)) -- it is kept.*/\1/p' <<<"$1"; }   # what send said -> the id
later() { # <who> <file>: one that was kept goes out. 9: another program has it
    ( export AVATAR_ROOT="$T/$1" NOSTR_MAILBOX_NSEC="${K[$1]}" NOSTR_MAILBOX_RELAY="$via" MAILBOX_ENVELOPE=1
      source "$program"; [[ -z "${unarchived:-}" ]] || archive_sent() { return 1; }
      md_init; outbox_take "$2" || exit 9
      outbox_send || { rc=$?; echo "$PUBLISH_WHY"; exit "$rc"; } ) 2>&1; }

# --- nobody there: the letter is kept and goes out later --------------------------------------------------
part_kept() {
via="$NOBODY"; out="$(mb a send b --subject s "one")"; rc=$?; one="$(kept "$out")"; f="$(waiting a)"
check "nobody there: exit 3, and it says that it is kept"     "$([[ "$rc" == 3 && -n "$one" ]] && grep -q 'NOT SENT YET' <<<"$out"; echo $?)"
check "the signed letter is in the outbox, not in .Sent"      "$([[ "$f" == "$T/a/mail/.Outbox/cur/"*".$one" && "$(jq -r .id "$f")" == "$one" && "$(archived a)" == 0 ]]; echo $?)"
later a "$f" >/dev/null; rc=$?
check "still nobody there: it stays"                          "$([[ "$rc" == 3 && -s "$f" && "$(archived a)" == 0 ]]; echo $?)"
via="$ONE"; later a "$f" >/dev/null; rc=$?
check "then a relay takes it: in .Sent, the outbox is empty"  "$([[ "$rc" == 0 && -z "$(waiting a)" ]] && has "$(file a .Sent "$one")" "Subject: s"; echo $?)"
mb b fetch >/dev/null
check "  and b gets it under the same id"                     "$([[ -n "$(file b . "$one")" ]]; echo $?)"

via="$NOBODY"; two="$(kept "$(mb a send b "two")")"; f="$(waiting a)"
via="$ONE"; NOSTR_SECRET_KEY="${K[a]}" nak event --auth "$ONE" < "$f" >/dev/null 2>&1     # as if killed after the relay's yes
mb b fetch >/dev/null; held="$(file b . "$two")"
unarchived=1 later a "$f" >/dev/null; rc=$?
check "it goes out, but cannot be archived: it stays"         "$([[ "$rc" == 2 && -s "$f" && -z "$(file a .Sent "$two")" ]]; echo $?)"
later a "$f" >/dev/null; rc=$?
check "the relay has it already: that is a yes"               "$([[ -n "$held" && "$rc" == 0 && -z "$(waiting a)" && -n "$(file a .Sent "$two")" ]]; echo $?)"
out="$(mb b fetch)"
check "  and b has it once"                                   "$(grep -q 'claimed 0 new' <<<"$out" && [[ "$(find "$T/b/mail" -type f -name "*.$two.*" -not -path '*/.Acks/*' | wc -l)" == 1 ]]; echo $?)"

via="$NOBODY"
for n in 4 16 40; do     # on a busy machine the end can come before the letter is kept, and then `send` itself says no
    three="$(kept "$(mb a send b --exp "$n" "three")")"; [[ -z "$three" ]] || break
done
f="$(waiting a)"
end="$(jq -r '.tags[] | select(.[0] == "expiration") | .[1]' "$f")"
until (( $(date +%s) >= ${end:-0} )); do sleep 0.1; done
via="$ONE"; out="$(later a "$f")"; rc=$?
check "its end came first: gone, and not in .Sent"            "$([[ -n "$three" && "$rc" == 4 && -z "$(waiting a)" && -z "$(file a .Sent "$three")" ]] && grep -q 'its end came first' <<<"$out"; echo $?)"
for n in 1 2 3; do got="$(NOSTR_SECRET_KEY="${K[b]}" timeout 15 nak req --auth -k 3838 -i "$two" -i "$three" "$ONE" </dev/null 2>/dev/null | jq -r .id)"; [[ -z "$got" ]] || break; done
is    "  and the relay never got it"                          "$got" "$two"

question="$(sent "$(mb b send a "to a")")"; mb a fetch >/dev/null
via="$NOBODY"; out="$(mb a reply "$question" "an answer")"; rc=$?; answer="$(kept "$out")"
check "an answer is kept too, and what it answers is marked"  "$([[ "$rc" == 3 && -n "$answer" && "$(file a . "$question")" == *":2,SR" ]]; echo $?)"
via="$ONE"; anew="$(sent "$(mb a send b --first "${answer:0:12}" "an answer")")"; later a "$(waiting a)" >/dev/null
is    "  later it still says what it answers"                 "$(tags "$(raw "$answer" "$ONE")" e)" "[[\"e\",\"$question\",\"\",\"root\"]]"
is    "  so does one sent anew while the first lay there"     "$(tags "$(raw "$anew" "$ONE")" e)" "[[\"e\",\"$question\",\"\",\"root\"]]"
for _ in 1 2 3; do mb b fetch >/dev/null; [[ -n "$(file b . "$answer")$(file b . "$anew")" ]] && break; done    # now and then nak does not sign in
check "  and b has the two once"                              "$([[ -n "$answer" && -n "$anew" && "$(find "$T/b/mail" -type f \( -name "*.$answer.*" -o -name "*.$anew.*" \) -not -path '*/.Acks/*' | wc -l)" == 1 ]]; echo $?)"
}

# --- killed while it is being sent --------------------------------------------------------------------------
part_killed() {
# Takes the connection and never says a word: nak gives up after some seconds. One line for each who asks.
"$PY" -I -c 'import socket
s = socket.create_server(("127.0.0.1", 0)); print(s.getsockname()[1], flush=True); held = []
while True: held.append(s.accept()[0]); print("asked", flush=True)' > "$T/silent" 2>&1 & PIDS+=( $! )
for _ in $(seq 100); do [[ -s "$T/silent" ]] && break; sleep 0.1; done
AVATAR_ROOT="$T/a" NOSTR_MAILBOX_NSEC="${K[a]}" NOSTR_MAILBOX_RELAY="ws://127.0.0.1:$(head -1 "$T/silent")" MAILBOX_ENVELOPE=1 \
    "$program" send b "text" >/dev/null 2>&1 & pid=$!
for _ in $(seq 200); do grep -q asked "$T/silent" && break; sleep 0.05; done
f="$(waiting a)"
via="$ONE"; later a "$f" >/dev/null; rc=$?
check "while it is being sent nobody else takes it"           "$([[ "$rc" == 9 && -s "$f" ]]; echo $?)"
kill -9 "$pid"; wait "$pid" 2>/dev/null; rc=$?
check "killed on the way: it is still there, not in .Sent"    "$([[ "$rc" == 137 && -s "$f" && "$(archived a)" == 0 ]]; echo $?)"
check "  its nak still asks, and has it until it ends"        "$([[ -s "$f" ]] && ! flock -n "$f" true; echo $?)"
check "  then it is free"                                     "$([[ -s "$f" ]] && flock -w 20 "$f" true; echo $?)"
later a "$f" >/dev/null; rc=$?; mb b fetch >/dev/null; id="${f##*.}"
check "  and goes out, once"                                  "$([[ "$rc" == 0 && -n "$id" && -z "$(waiting a)" && -n "$(file a .Sent "$id")" && -n "$(file b . "$id")" ]]; echo $?)"
}

# --- a relay that says no, told from nobody there -------------------------------------------------------------
part_no() {
K[d]="$(nak key generate)"; P[d]="$(printf %s "${K[d]}" | nak key public)"; mkdir -p "$T/d/tools/nostr-mailbox" "$T/d/harness"     # the relays do not know d
echo "AVATAR_NAME=d" > "$T/d/harness/config"; list="$T/d/tools/nostr-mailbox/registry.json"
jq --arg d "${P[d]}" '. + {d: {npub: "npub-d", pubkey_hex: $d}}' "$T/a/tools/nostr-mailbox/registry.json" > "$list"
reads() { local n="$1"; shift    # <who> <relay ...>: these, in this order, once `via` is empty
    jq -n '{relays: [$ARGS.positional | to_entries[] | {name: "r\(.key)", url: .value}]}' --args "$@" > "$T/$n/tools/nostr-mailbox/relays.json"; }
via="$ONE"; out="$(mb d send b "text")"; rc=$?
check "the relay says no: exit 4, its own words, not kept"    "$([[ "$rc" == 4 && -z "$(waiting d)" && "$(archived d)" == 0 ]] && grep -q 'NOT SENT: refused.*restricted: this key is not on the allowlist' <<<"$out"; echo $?)"
via=""; reads d "$NOBODY" "$ONE"; mb d send b "text" >/dev/null; rc=$?
check "nobody at the first, the second says no: kept"         "$([[ "$rc" == 3 && "$(waiting d | wc -l)" == 1 ]]; echo $?)"
reads d "$ONE" "$NOBODY"; mb d send b "text" >/dev/null; rc=$?
check "the first says no, nobody at the second: kept"         "$([[ "$rc" == 3 && "$(waiting d | wc -l)" == 2 ]]; echo $?)"
reads d "$ONE" "$TWO"; later d "$(waiting d | head -1)" >/dev/null; rc=$?
check "then both say no: gone, and not in .Sent"              "$([[ "$rc" == 4 && "$(waiting d | wc -l)" == 1 && "$(archived d)" == 0 ]]; echo $?)"
jq 'del(.b)' "$list" > "$list.new" && mv "$list.new" "$list"; out="$(later d "$(waiting d)")"; rc=$?
check "whom it is for is not in the registry now: gone"       "$([[ "$rc" == 4 && -z "$(waiting d)" ]] && grep -q 'no longer in the registry' <<<"$out"; echo $?)"
reads a "$NOBODY" "$ONE"; out="$(mb a send b "text")"; rc=$?; id="$(sent "$out")"
check "nobody at the first, the second takes it: sent"        "$([[ "$rc" == 0 && -n "$id" && -z "$(waiting a)" && -n "$(file a .Sent "$id")" ]] && grep -qF "via $ONE" <<<"$out"; echo $?)"

says() { # <what nak said behind "publishing to ..."> -> no, or away
    ( export AVATAR_ROOT="$T/a"; source "$program"
      if relay_says_no "connecting to 127.0.0.1:1... ok."$'\n'"publishing to ws://127.0.0.1:1... $1"$'\n'"failed to publish to any of the relays"; then echo no; else echo away; fi ); }
who="authenticating as npub14k...zdpl4..."; unknown="failed: msg: auth-required: sign in with an allowlisted key"     # nak's words, measured
is "no: its own reason"                                       "$(says "failed: msg: blocked: not this one")" no
is "no: without a reason"                                     "$(says "failed: msg: ")" no
is "no: it refused the sign-in"                               "$(says "$who auth error: msg: restricted: not on the list. $unknown")" no
is "not now: rate-limited"                                    "$(says "failed: msg: rate-limited: slow down")" away
is "not now: error"                                           "$(says "failed: msg: error: could not write")" away
is "away: it hung up"                                         "$(says "failed: relay: failed to get reader")" away
is "away: it never answered"                                  "$(says "failed: publish: context deadline exceeded")" away
is "away: the sign-in was not offered"                        "$(says "$who auth error: no challenge, can't AUTH. $unknown")" away
is "away: the sign-in was not answered"                       "$(says "$who auth error: publish: context deadline exceeded. $unknown")" away
is "not now: it could not look at the sign-in"                "$(says "$who auth error: msg: error: could not look. $unknown")" away

envelope=""; via="$NOBODY"; out="$(mb c send b --subject s "text"; echo "exit $?")"
is    "off: nobody there is said as before"                   "$out" "$(program="$BEFORE" mb c send b --subject s "text"; echo "exit $?")"
check "  exit 4, and there is no outbox"                      "$([[ "$out" == *"exit 4" && -d "$T/c/mail" && ! -e "$T/c/mail/.Outbox" ]]; echo $?)"
}

# --- the ACKs -------------------------------------------------------------------------------------------
part_acks() {
on_relay() { local got    # <letter's id> -> [number, word, how the agent stands] of each ACK that lies there for it
    for _ in 1 2 3; do    # now and then nak does not sign in
        got="$(NOSTR_SECRET_KEY="${K[a]}" timeout 15 nak req --auth -k 7 --tag "e=$1" "$ONE" </dev/null 2>/dev/null)"; [[ -n "$got" ]] && break; done
    jq -sc 'map(.tags | map({(.[0]): .[1]}) | add | [(.n | tonumber? // .), .ack, .agent]) | sort' <<<"$got"; }
forge() { local n=(); [[ -n "$4" ]] && n=( --tag "n=$4" )    # <by> <letter's id> <word> <number or nothing>: made later than all others
    for _ in 1 2 3; do
        NOSTR_SECRET_KEY="${K[$1]}" timeout 15 nak event --auth --created-at "$(( $(date +%s) + 5 ))" -k 7 --tag "e=$2" --tag "p=${P[a]}" --tag "k=3838" \
            --tag "ack=$3" "${n[@]}" -c "+" "$ONE" </dev/null >/dev/null 2>&1 && return 0; done
    return 1; }
state() { local lie i name="${2:-$1}"; lie="$(on_relay "$name" | jq length)"    # a fetches until it has what lies there: now and then nak does not sign in
    for i in 1 2 3; do mb a fetch >/dev/null; (( $(find "$T/a/mail/.Acks/cur" -name "*.ack-$name-*" | wc -l) >= lie )) && break; done
    mb a list --all | awk -v id="${1:0:8}" '$2 == id { print $1 }'; }    # <letter's id> [the first one's] -> what a knows

one="$(sent "$(mb a send b --cont ANSWER "a question")")"; mb b fetch >/dev/null
is    "it has arrived"                                        "$(state "$one")" arrived
mb b read "$one" >/dev/null; mb b read "$one" >/dev/null
is    "it is read"                                            "$(state "$one")" read
out="$(mb b ack "${one:0:8}" left --agent free)"; rc=$?
check "the command tells its sender"                          "$([[ "$rc" == 0 && "$out" == *"told a: left, free  ($one)"* ]]; echo $?)"
is    "  who knows it"                                        "$(state "$one")" left
is    "each has the next number, a second read sends none"    "$(on_relay "$one")" '[[1,"arrived",null],[2,"read",null],[3,"left","free"]]'
forge b "$one" arrived 2; rc=$?
is    "a lower number that comes later does not count"        "$rc $(state "$one")" "0 left"
forge c "$one" read 9; rc=$?
is    "one from somebody it did not go to does not count"     "$rc $(state "$one")" "0 left"
forge b "$one" read 9x && forge b "$one" read 9999999999 && forge b "$one" gone 9; rc=$?
is    "nor a number that is none, nor a word that is none"    "$rc $(state "$one")" "0 left"
two="$(sent "$(mb a send b "text")")"; forge b "$two" delivered ""; rc=$?
is    "one from before, delivered: it has arrived"            "$rc $(state "$two")" "0 arrived"
envelope=""; four="$(sent "$(mb a send b --subject four "text")")"; mb b fetch >/dev/null; state "$four" >/dev/null; envelope=1
is    "  also one that was fetched before the switch was on"  "$(mb a list --all | awk -v id="${four:0:8}" '$2 == id { print $1 }')" arrived

three="$(sent "$(mb a send b "text")")"; mb b fetch >/dev/null
( for word in arrived read left; do mb b ack "$three" "$word" >/dev/null & done; wait )
is    "three at the same time: no number twice"               "$(on_relay "$three" | jq -c 'map(.[0])')" "[1,2,3,4]"
via="$NOBODY"; out="$(mb b ack "$three" read)"; rc=$?; via="$ONE"
check "nobody there: exit 3, and it says so"                  "$([[ "$rc" == 3 && "$out" == *"ACK NOT SENT: "* ]]; echo $?)"
mb b ack "$three" left --agent busy >/dev/null
is    "  its number is not given again"                       "$(on_relay "$three" | jq -c '[map(.[0]), .[-1]]')" '[[1,2,3,4,6],[6,"left","busy"]]'
is    "  and the disk says which ones a relay took"            "$(cd "$T/b/mail/.Acks/out" && printf '%s\n' "$three"-* | cut -d- -f2 | sort -n | xargs)" "1.sent 2.sent 3.sent 4.sent 5 6.sent"

via="$NOBODY"; first="$(kept "$(mb a send b "text")")"; via="$ONE"
anew="$(sent "$(mb a send b --first "$first" "text")")"; mb b fetch >/dev/null; mb b ack "$anew" left >/dev/null
is    "for one sent anew they name the first one"             "$(on_relay "$first")" '[[1,"arrived",null],[2,"left",null]]'
is    "  and its sender knows it, the first one still unsent"  "$(state "$anew" "$first")" left

no() { local out rc; out="$(mb "$@")"; rc=$?; [[ "$rc" == 1 && "$out" == *"$words"* ]]; }    # words=... <who> <arguments>: refused, and why
check "another word is refused"                               "$(words="usage: mailbox ack" no b ack "$three" gone; echo $?)"
check "  two words for the agent too"                         "$(words="--agent takes one word" no b ack "$three" left --agent "very busy"; echo $?)"
check "  a letter that we sent too"                           "$(words="no letter to us" no a ack "$three" read; echo $?)"
envelope=""
check "  and all with the switch off"                         "$(words="only with MAILBOX_ENVELOPE=1" no b ack "$three" read; echo $?)"
}

"part_$1"
echo ""
(( fails )) && { echo "$fails FAILED"; exit 1; }
echo "all good"
