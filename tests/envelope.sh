#!/usr/bin/env bash
# tests/envelope.sh -- MAILBOX_ENVELOPE=1: a letter says what it answers, which kind of
# answer it expects and when it is over, and the same letter counts once. Real relays.
#
#   GATED_RELAY=<nostr-relay>/relay/gated_relay.py [RELAY_PYTHON=python3] tests/envelope.sh [PART ...]
#
# Its parts need nothing of each other: each has relays and mailboxes of its own, and four
# run side by side. PART: off, story, refused, once, names, order; without one, all.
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
    (( $# )) || set -- off story refused once names order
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
[[ "$1" =~ ^(off|story|refused|once|names|order)$ ]] || { echo "no part $1"; exit 2; }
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
program="$MAILBOX"; envelope=1; over="$(sent "$(mb a send b --exp 4 "soon over")")"; envelope=""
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
check "its acks name the first one"                           "$([[ -n "$(find "$T/a/mail/.Acks/cur" -name "*.ack-$first-delivered.*")" && -n "$(find "$T/a/mail/.Acks/cur" -name "*.ack-$first-read.*")" ]]; echo $?)"
check "a's list says read for the one sent anew"              "$(grep -qE "^  read +${third:0:8} " <<<"$(mb a list --all)"; echo $?)"
later="$(sent "$(mb a send b --first "$first" "q1")")"; out="$(mb b fetch)"
check "the first one held, one sent anew comes: not again"    "$([[ -n "$later" ]] && grep -q 'claimed 0 new, skipped' <<<"$out" && [[ -z "$(file b . "$later")" ]]; echo $?)"
ack="$(NOSTR_SECRET_KEY="${K[a]}" timeout 15 nak req --auth -k 7 --tag "p=${P[a]}" "$ONE" </dev/null 2>/dev/null)"
check "each ack has an end, a day from now"                   "$([[ -n "$ack" ]] && jq -se 'map(select(any(.tags[]; .[0] == "e" and .[1] == "'"$first"'"))) | length > 0 and all(.[]; . as $e | [.tags[] | select(.[0] == "expiration") | .[1] | tonumber - $e.created_at] | length == 1 and .[0] >= 86399 and .[0] <= 86430)' >/dev/null <<<"$ack"; echo $?)"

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

"part_$1"
echo ""
(( fails )) && { echo "$fails FAILED"; exit 1; }
echo "all good"
