#!/usr/bin/env bash
# tests/envelope.sh -- MAILBOX_ENVELOPE=1: a letter says what it answers, which kind of
# answer it expects and when it is over, the same letter counts once, one that nobody took
# is kept, of its ACKs the highest number counts, and `run` says all of it. Real relays.
#
#   GATED_RELAY=<nostr-relay>/relay/gated_relay.py [RELAY_PYTHON=python3] tests/envelope.sh [PART ...]
#
# Its parts need nothing of each other: each has relays and mailboxes of its own, and four
# run side by side. PART: off, story, refused, once, names, order, kept, killed, no, acks, run,
# again, gaps, away, long, asks, mishap, took;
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
    (( $# )) || set -- off story refused once names order kept killed no acks run again gaps away long asks mishap took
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
[[ "$1" =~ ^(off|story|refused|once|names|order|kept|killed|no|acks|run|again|gaps|away|long|asks|mishap|took)$ ]] || { echo "no part $1"; exit 2; }
ONE="ws://127.0.0.1:$P1"; TWO="ws://127.0.0.1:$P2"
T="$(mktemp -d)"
export HOME="$T/home"; mkdir -p "$HOME"   # nak keeps state in ~/.config/nak
PIDS=()
cleanup() { (( ${#PIDS[@]} )) && { kill "${PIDS[@]}"; kill -CONT "${PIDS[@]}"; } 2>/dev/null; rm -rf "$T"; }
trap cleanup EXIT

if [[ -z "$BEFORE" ]]; then
    BEFORE="$T/before"
    git -C "$here/.." show 08f7533:mailbox > "$BEFORE" 2>/dev/null && chmod +x "$BEFORE" \
        || { echo "the mailbox at 08f7533 is not in this checkout: set MAILBOX_BEFORE to a copy of it"; exit 1; }
fi

declare -A K P
for n in a b c; do K[$n]="$(nak key generate)"; P[$n]="$(printf %s "${K[$n]}" | nak key public)"; done

relay() { # <name> <port>
    printf '[network]\naddress = "127.0.0.1"\nport = %s\n[gate]\nrelay_urls = ["ws://127.0.0.1:%s"]\n[authorization]\npubkey_whitelist = [%s]\n[limits]\nmax_event_bytes = %s\n' \
        "$2" "$2" "$(printf '"%s",' "${P[@]}")" "${most:-131072}" > "$T/$1.toml"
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
file() { find "$T/$1/mail/$2" -name tmp -prune -o -type f -name "*.$3.*" -print 2>/dev/null | head -1; } # <who> <"."|.Sent> <id>: one that is wholly there
takes() { local _; for _ in 1 2 3 4 5; do mb "$1" fetch >/dev/null; [[ -z "$(file "$1" . "$2")" ]] || return 0; done; return 1; }   # <who> <id>: fetches until it is there. Now and then nak does not sign in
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
envelope=""; answer="$(sent "$(mb b reply "$over" "text")")"; envelope=1      # and so does b's own archive
anew="$(sent "$(mb b send a --first "$answer" "text")")"; mb a fetch >/dev/null
is    "on: an answer from before, sent anew, names it too"    "$(tags "$(raw "$anew" "$ONE")" e)" "[[\"e\",\"$over\",\"\",\"root\"]]"
check "  and is taken in"                                     "$([[ -n "$anew" && -n "$(file a . "$anew")" ]]; echo $?)"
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
      [[ -z "${mishap:-}" ]] || eval "$mishap"
      md_init; outbox_take "$2" || exit 9
      outbox_send || { rc=$?; echo "$PUBLISH_WHY"; exit "$rc"; } ) 2>&1; }

reads() { local n="$1"; shift    # <who> <relay ...>: these, in this order, once `via` is empty
    jq -n '{relays: [$ARGS.positional | to_entries[] | {name: "r\(.key)", url: .value}]}' --args "$@" > "$T/$n/tools/nostr-mailbox/relays.json"; }
forge() { local n=(); [[ -n "$4" ]] && n=( --tag "n=$4" ); [[ -z "${5:-}" ]] || n+=( --tag "expiration=$5" )
    # <by> <letter's id> <word> <number or nothing> [end]: made later than all others
    for _ in 1 2 3; do
        NOSTR_SECRET_KEY="${K[$1]}" timeout 15 nak event --auth --created-at "$(( $(date +%s) + 5 ))" -k 7 --tag "e=$2" --tag "p=${P[a]}" --tag "k=3838" \
            --tag "ack=$3" "${n[@]}" -c "+" "$ONE" </dev/null >/dev/null 2>&1 && return 0; done
    return 1; }
# Behind it in PATH, what a program has verified stands in $T/looked: the proof that it came, when the program says nothing of it.
looks() { mkdir "$T/look"; : > "$T/looked"; cat > "$T/look/nak" <<END
#!/usr/bin/env bash
[[ "\$1" == verify ]] || exec "$(command -v nak)" "\$@"
ev="\$(cat)"; printf '%s\n' "\$ev" >> "$T/looked"; printf '%s' "\$ev" | "$(command -v nak)" verify
END
chmod +x "$T/look/nak"; }
# Takes the connection and never says a word: nak gives up after some seconds. One line for each who asks.
silent() {
"$PY" -I -c 'import socket
s = socket.create_server(("127.0.0.1", 0)); print(s.getsockname()[1], flush=True); held = []
while True: held.append(s.accept()[0]); print("asked", flush=True)' > "$T/silent" 2>&1 & PIDS+=( $! )
for _ in $(seq 100); do [[ -s "$T/silent" ]] && break; sleep 0.1; done
}

# --- nobody there: the letter is kept and goes out later --------------------------------------------------
part_kept() {
via="$NOBODY"; out="$(mb a send b --subject s "one")"; rc=$?; one="$(kept "$out")"; f="$(waiting a)"
check "nobody there: exit 7, and it says that it is kept"     "$([[ "$rc" == 7 && -n "$one" ]] && grep -q 'NOT SENT YET' <<<"$out"; echo $?)"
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
unarchived=1 later a "$f" >/dev/null; rc=$?; f="$T/a/mail/.Outbox/took/${f##*/}"
check "the relay has it already: a yes, but no archive: stays" "$([[ "$rc" == 2 && -s "$f" && -z "$(file a .Sent "$two")" ]]; echo $?)"
later a "$f" >/dev/null; rc=$?
check "  then it can be archived: in .Sent, and gone here"    "$([[ -n "$held" && "$rc" == 0 && -z "$(waiting a)" && -n "$(file a .Sent "$two")" ]]; echo $?)"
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
check "an answer is kept too, and what it answers is marked"  "$([[ "$rc" == 7 && -n "$answer" && "$(file a . "$question")" == *":2,SR" ]]; echo $?)"
via="$ONE"; anew="$(sent "$(mb a send b --first "${answer:0:12}" "an answer")")"; later a "$(waiting a)" >/dev/null
is    "  later it still says what it answers"                 "$(tags "$(raw "$answer" "$ONE")" e)" "[[\"e\",\"$question\",\"\",\"root\"]]"
is    "  so does one sent anew while the first lay there"     "$(tags "$(raw "$anew" "$ONE")" e)" "[[\"e\",\"$question\",\"\",\"root\"]]"
for _ in 1 2 3; do mb b fetch >/dev/null; [[ -n "$(file b . "$answer")$(file b . "$anew")" ]] && break; done    # now and then nak does not sign in
check "  and b has the two once"                              "$([[ -n "$answer" && -n "$anew" && "$(find "$T/b/mail" -type f \( -name "*.$answer.*" -o -name "*.$anew.*" \) -not -path '*/.Acks/*' | wc -l)" == 1 ]]; echo $?)"
}

# --- a letter that a relay took and that cannot be archived; and one that is taken back ---------------------
part_took() {
box="$T/a/mail/.Outbox"; via="$ONE"; mkdir -p "$T/a/mail/.Sent/tmp"
lie() { echo "$(find "$box/cur" -type f 2>/dev/null | wc -l) $(find "$box/took" -type f 2>/dev/null | wc -l)"; }      # still to be sent, and only without a copy
stuck() { chmod a-w "$T/a/mail/.Sent/tmp"; out="$(mb a send "$@")"; rc=$?; id="$(sed -n 's/.*letter to b  (\([0-9a-f]\{64\}\)).*/\1/p' <<<"$out")"; id="${id:-none}"; }
room() { chmod u+w "$T/a/mail/.Sent/tmp"; }
came() { local _; for _ in 1 2 3; do mb b fetch >/dev/null; [[ -z "$(file b . "$1")" ]] || break; done; [[ -n "$(file b . "$1")" ]]; echo $?; }
hdr_to() { sed -n '/^$/q; s/^To: //p' "${1:-/dev/null}"; }
wait_for() { via="$NOBODY"; id="$(kept "$(mb a send b "$1")")"; id="${id:-none}"; via="$ONE"; }

stuck b "one"
is    "no room in .Sent: 7, and that no \`run\` is at work"      "$rc $(lie) $(grep -c 'has to be started' <<<"$out")" "7 0 1 1"
check "  \`list --all\`: not archived"                         "$(grep -qE "^  not archived +${id:0:8}  to b" <<<"$(mb a list --all)"; echo $?)"
via="$NOBODY"; out="$(mb a delete "$id")"; rc=$?; via="$ONE"
is    "  \`delete\` without a relay: nothing changed"          "$rc $(lie) $(grep -c 'nothing changed' <<<"$out")" "1 0 1 1"
out="$(mb a delete "${id:0:8}")"; rc=$?
is    "  with one, by 8 characters: unsent, nobody gets it"    "$rc $(lie) $(grep -c "unsent $id" <<<"$out") $(came "$id")" "0 0 1 1 1"
room; mb a delete "$id" >/dev/null; rc=$?
is    "  room again: archived, and marked as unsent"           "$rc $(lie) $(file a .Sent "$id" | sed 's/.*://')" "0 0 0 2,ST"

unheard='eval "real_$(declare -f nak_put)"; nak_put() { real_nak_put "$@"; return 124; }'
wait_for "two"; f="$(find "$box/cur" -name "*.$id")"
mishap="$unheard" later a "$f" >/dev/null; rc=$?
is    "a relay stored it, its answer never came: it stays"     "$rc $(lie)" "3 1 0"
out="$(mb a delete "$id")"; rc=$?
is    "  taken back: the relay is asked too, nobody gets it"   "$rc $(lie) $(grep -c 'no relay serves it' <<<"$out") $(came "$id")" "0 0 0 1 1"
wait_for "three"; via="$NOBODY"; out="$(mb a delete "$id")"; rc=$?; via="$ONE"
is    "taken back without a relay: gone, and what is not known" "$rc $(lie) $(grep -c 'may have it all the same' <<<"$out")" "0 0 0 1"

# No `run`: the ACK is what says that a relay has it. Now and then nak does not sign in, and a `fetch` finds nothing.
wait_for "four"; f="$(find "$box/cur" -name "*.$id")"; mishap="$unheard" later a "$f" >/dev/null; rc=$?; got="$(came "$id")"; worst=0
for _ in 1 2 3 4 5; do mb a fetch >/dev/null || worst=$?; [[ -z "$(file a .Sent "$id")" ]] || break; done
is    "its ACK comes, and no \`run\`: archived, \`fetch\` is 0" "$rc $got $worst $(lie) $([[ -n "$(file a .Sent "$id")" ]]; echo $?)" "3 0 0 0 0 0"
mb a fetch >/dev/null; rc=$?
is    "  the ACK is there, once, and the next \`fetch\` is 0"  "$rc $(grep -cE "^  arrived +${id:0:8}  to b" <<<"$(mb a list --all)") $(find "$T/a/mail/.Acks/cur" -name "*.ack-$id-*" | wc -l)" "0 1 1"
wait_for "five"; f="$(find "$box/cur" -name "*.$id")"; looks; forge c "$id" arrived 1; worst=0
for _ in 1 2 3 4 5; do PATH="$T/look:$PATH" mb a fetch >/dev/null || worst=$?; grep -q "$id" "$T/looked" && break; done
is    "an ACK of one it is not for: it stays, \`fetch\` is 0"  "$(grep -q "$id" "$T/looked"; echo $?) $worst $(lie)" "0 0 1 0"
rm -f "${f:-none}"

up a; stuck b --exp 20 "short"; after=$(( $(date +%s) + 23 ))
is    "with \`run\` at work: no word of starting it"           "$rc $(grep -c 'Do not send it again' <<<"$out") $(grep -c 'has to be started' <<<"$out")" "7 1 0"
while (( $(date +%s) <= after )); do sleep 0.2; done; sleep 6     # its end, and one more round of the outbox
is    "  over, and no room yet: \`run\` does not say \`not_sent\`" "$(lines a '.line == "not_sent"' .id | wc -l) $(lie)" "0 0 1"
room; seen a ".id == \"$id\" and .line == \"letter\""
for _ in $(seq 300); do [[ "$(lie)" == "0 0" ]] && break; sleep 0.1; done; down a
is    "  room again: archived, and its line"                   "$([[ -n "$(file a .Sent "$id")" ]]; echo $?) $(lie) $(lines a ".id == \"$id\"" .line | sort -u | xargs)" "0 0 0 letter"

stuck b "damaged later"; room; f="$(find "$box/took" -name "*.$id")"; [[ -z "$f" ]] || { head -c 60 "$f" > "$T/short"; cat "$T/short" > "$f"; }
out="$(later a "${f:-none}")"; rc=$?
is    "its file is damaged then: gone, but not \`not_sent\`"   "$rc $(lie) $(grep -c 'a relay took' <<<"$out") $(find "$T/a/mail/.run/not_sent" -type f 2>/dev/null | wc -l)" "0 0 0 1 0"

# Its copy takes the names from the registry.
list="$T/a/tools/nostr-mailbox/registry.json"; cp "$list" "$T/whole"
arrived() { local _; for _ in 1 2 3 4 5; do mb a fetch >/dev/null; grep -qE "^  arrived +${id:0:8}  to $1 " <<<"$(mb a list --all)" && break; done; echo $?; }
stuck b "a registry half written"; room; f="$box/took/$(find "$box/took" -name "*.$id" -printf '%f')"
mishap='head -c 60 "$T/whole" > "$MAILBOX_REGISTRY"' later a "$f" >/dev/null; rc=$?; cp "$T/whole" "$list"
is    "the registry is cut short then: it stays"               "$rc $(lie)" "3 0 1"
later a "$f" >/dev/null; rc=$?; f="$(file a .Sent "$id")"
is    "  whole again: archived, to b, and b's ACK counts"      "$rc $(lie) $(hdr_to "$f") $(came "$id") $(arrived b)" "0 0 0 b <npub-b@nostr> 0 0"
stuck b "to somebody without a name"; room; jq 'del(.b)' "$T/whole" > "$list"
later a "$(find "$box/took" -name "*.$id")" >/dev/null; rc=$?; cp "$T/whole" "$list"; f="$(file a .Sent "$id")"
is    "b is no longer in the registry then: to b's key"        "$rc $(lie) $(hdr_to "$f")" "0 0 0 ${P[b]} <${P[b]}@nostr>"
is    "  b is in it again: b's ACK counts"                     "$(came "$id") $(arrived "${P[b]}")" "0 0"

# What `not_sent` cannot know. On a busy machine the end can come before the relay has it.
for n in 8 20 45; do
    id="$(via="$NOBODY"; kept "$(mb a send b --exp "$n" "the yes got lost")")"; id="${id:-none}"
    f="$(find "$box/cur" -name "*.$id")"; mishap="$unheard" later a "${f:-none}" >/dev/null; rc=$?; [[ "$rc" != 3 ]] || break
done
end="$(jq -r '.tags[] | select(.[0] == "expiration") | .[1]' "${f:-/dev/null}")"
until (( $(date +%s) > ${end:-0} )); do sleep 0.1; done
via="$NOBODY"; later a "${f:-none}" >/dev/null; got=$?; via="$ONE"
is    "its yes got lost, no relay until its end: \`not_sent\`" "$rc $got $(lie)" "3 4 0 0"
is    "  and that a relay may have it, as it has"              "$(jq -r .why "$T/a/mail/.run/not_sent/$id") $([[ -n "$(raw "$id" "$ONE")" ]]; echo $?)" "its end came first; a relay that did not answer may have it 0"

# A mailbox last used by a program without that folder, and one that was never used.
wait_for "no folder"; rmdir "$box/took"; out="$(mb a delete "$id")"; rc=$?
is    "\`delete\` without the folder \`took\`: taken back"     "$rc $(lie) $(grep -c 'taken back' <<<"$out")" "0 0 0 1"
wait_for "no folder"; rmdir "$box/took"; out="$(mb a delete "${id:0:8}")"; rc=$?
is    "  by 8 characters too"                                  "$rc $(lie) $(grep -c 'taken back' <<<"$out")" "0 0 0 1"
[[ ! -e "$T/c/mail" ]]; got=$?; out="$(mb c delete "$id")"; rc=$?
is    "\`delete\` in a mailbox never used: 1, and it says why" "$got $rc $(grep -c 'no sent message with id' <<<"$out")" "0 1 1"
}

# --- a mistake of a moment takes no letter away; what is kept is seen, and can be taken back ----------------
part_mishap() {
list="$T/a/tools/nostr-mailbox/registry.json"; cp "$list" "$T/whole"; box="$T/a/mail/.Outbox/cur"; all=()
leave() { via="$NOBODY"; id="$(kept "$(mb a send "$@")")"; via="$ONE"; f="$(find "$box" -name "*.${id:-none}")"; }     # one more is kept -> id, f
stays() { echo "$rc $([[ -n "$f" && -s "$f" ]] && echo there || echo gone)"; }
leave b "one"; all+=( "$id" ); mishap='head -c 60 "$T/whole" > "$MAILBOX_REGISTRY"' later a "$f" >/dev/null; rc=$?; cp "$T/whole" "$list"
is    "the registry is cut short just then: it stays"         "$(stays)" "3 there"
leave b "two"; all+=( "$id" ); mishap=': > "$MAILBOX_REGISTRY"' later a "$f" >/dev/null; rc=$?; cp "$T/whole" "$list"
is    "the registry is empty just then: it stays"             "$(stays)" "3 there"
leave b "three"; all+=( "$id" ); mishap='jq() { return 5; }' later a "$f" >/dev/null; rc=$?
is    "jq fails just then: it stays"                          "$(stays)" "3 there"
leave b "four"; all+=( "$id" ); reads a "$ONE"; jq '.b.relays = ["elsewhere"]' "$T/whole" > "$list"; via=""; later a "$f" >/dev/null; rc=$?; via="$ONE"; cp "$T/whole" "$list"
is    "none of our relays is one they read just then: it stays" "$(stays)" "1 there"
for f in "$box"/*; do later a "$f" >/dev/null; done
for _ in 1 2 3; do mb b fetch >/dev/null; got=""; for id in "${all[@]}"; do [[ -n "$(file b . "${id:-none}")" ]] && got+=x; done; [[ "$got" == xxxx ]] && break; done
is    "  and all four go out once it is over"                 "$got $(waiting a | wc -l)" "xxxx 0"

for what in empty zeros; do
    leave b "$what"; if [[ "$what" == empty ]]; then : > "$f"; else head -c 300 /dev/zero > "$f"; fi
    later a "$f" >/dev/null; rc=$?
    is "its file is damaged ($what): gone, and \`run\` hears that it is lost" "$rc $([[ -e "$f" ]]; echo $?) $(jq -r '[.id, .why] | join(" ")' "$T/a/mail/.run/not_sent/${id:-none}" 2>&1)" "4 1 $id its file is damaged, the letter is lost"
done
mkdir "$T/nosync"; printf '#!/bin/sh\nexit 1\n' > "$T/nosync/sync"; chmod +x "$T/nosync/sync"; via="$NOBODY"
out="$(PATH="$T/nosync:$PATH" mb a send b "text")"; rc=$?; via="$ONE"
is    "the disk does not take it: exit 1, and it is not kept"  "$rc $(waiting a | wc -l) $(grep -c 'NOT SENT: .*cannot be written' <<<"$out")" "1 0 1"
leave b "text"; mishap='nak_put() { echo "publishing to $2... failed: msg: duplicate: have it already" >&2; return 123; }' later a "$f" >/dev/null; rc=$?
is    "the relay has it already and says so with a no: a yes" "$rc $(waiting a | wc -l) $([[ -n "$(file a .Sent "${id:-none}")" ]]; echo $?)" "0 0 0"

leave b --subject "a look at it" "text"
check "\`list --all\` shows what is kept"                      "$(grep -qE "^  not sent yet +${id:0:8}  to b +a look at it$" <<<"$(mb a list --all)"; echo $?)"
check "  \`list\` does not"                                    "$(mb a list | grep -q "${id:0:8}"; [[ $? == 1 ]]; echo $?)"
exec 9< "$f"; flock 9; out="$(mb a delete "$id" 9<&-)"; rc=$?; exec 9<&-
is    "while it is being sent it is not taken back"           "$(stays) $(grep -c 'is just being sent' <<<"$out")" "1 there 1"
out="$(mb a delete "$id")"; rc=$?
is    "then it is: no longer there, and never sent"           "$(stays) $(grep -c 'taken back' <<<"$out") $(file a .Sent "$id")" "0 gone 1 "

# With `run`: what stays for another reason than an absent relay holds up no other letter, and is not tried at each look.
mkdir "$T/count"; cat > "$T/count/nak" <<END
#!/usr/bin/env bash
[[ "\$1" == event && " \$* " != *" -k "* ]] && date +%s >> "$T/tries"
[[ "\$1" == decrypt ]] && date +%s >> "$T/copies"
exec "$(command -v nak)" "\$@"
END
chmod +x "$T/count/nak"
leave c "no way to c"; none="$id"; way="$f"; sleep 1.1; leave b "after it"
jq '.c.relays = ["elsewhere"]' "$T/whole" > "$list"; via=""; PATH="$T/count:$PATH" up a; via="$ONE"
for _ in $(seq 600); do [[ -e "$f" || -e "$T/a/mail/.Outbox/took/${f##*/}" ]] || break; sleep 0.1; done      # archived first, and only then out of the outbox
is    "one without a way stays, the one behind it goes out"   "$([[ -n "$(file a .Sent "${id:-none}")" ]]; echo $?) $([[ -n "$way" && -s "$way" ]]; echo $?)" "0 0"
for _ in $(seq 50); do mb a delete "$none" >/dev/null && break; sleep 0.1; done; cp "$T/whole" "$list"
chmod a-w "$T/a/mail/.Sent/tmp"; : > "$T/tries"; : > "$T/copies"; out="$(PATH="$T/count:$PATH" mb a send b "no room for it")"; rc=$?
id="$(sed -n 's/.*letter to b  (\([0-9a-f]\{64\}\)).*/\1/p' <<<"$out")"
is    "sent, but it cannot be archived: exit 7, and what to do" "$rc ${#id} $(grep -c 'Do not send it again' <<<"$out")" "7 64 1"
for _ in $(seq 600); do (( $(wc -l < "$T/copies") >= 4 )) && break; sleep 0.1; done
gap="$(awk 'NR > 2 && (least == "" || $1 - last < least) {least = $1 - last} {last = $1} END {print least + 0}' "$T/copies")"
check "  \`run\` tries it every MAILBOX_RETRY seconds, no more ($gap)" "$((gap >= 4 ? 0 : 1))"
is    "  and asks no relay again"                              "$(wc -l < "$T/tries")" "1"
chmod u+w "$T/a/mail/.Sent/tmp"
for _ in $(seq 300); do [[ -z "$(waiting a)" ]] && break; sleep 0.1; done; down a
for _ in 1 2 3; do mb b fetch >/dev/null; [[ -n "$(file b . "${id:-none}")" ]] && break; done
is    "  then it is archived, and b has it once"              "$(waiting a | wc -l) $(find "$T/a/mail/.Sent" "$T/b/mail/new" "$T/b/mail/cur" -type f -name "*.${id:-none}.*" | wc -l)" "0 2"
}

# --- killed while it is being sent --------------------------------------------------------------------------
part_killed() {
silent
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
via="$ONE"; out="$(mb d send b "text")"; rc=$?
check "the relay says no: exit 4, its own words, not kept"    "$([[ "$rc" == 4 && -z "$(waiting d)" && "$(archived d)" == 0 ]] && grep -q 'NOT SENT: refused.*restricted: this key is not on the allowlist' <<<"$out"; echo $?)"
via=""; reads d "$NOBODY" "$ONE"; mb d send b "text" >/dev/null; rc=$?
check "nobody at the first, the second says no: kept"         "$([[ "$rc" == 7 && "$(waiting d | wc -l)" == 1 ]]; echo $?)"
reads d "$ONE" "$NOBODY"; mb d send b "text" >/dev/null; rc=$?
check "the first says no, nobody at the second: kept"         "$([[ "$rc" == 7 && "$(waiting d | wc -l)" == 2 ]]; echo $?)"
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
five="$(sent "$(mb a send b "text")")"; ack="$T/a/mail/.Acks/cur/$(date +%s)"
: > "$ack.aa.ack-$five-read.b"; : > "$ack.bb.ack-$five-delivered.b"
is    "  two from before, of the same second: read goes first" "$(mb a list --all | awk -v id="${five:0:8}" '$2 == id { print $1 }')" read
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
alone="$(sent "$(mb a send b "nobody fetches it")")"
late="$( export AVATAR_ROOT="$T/a" NOSTR_MAILBOX_NSEC="${K[a]}" NOSTR_MAILBOX_RELAY="$via" MAILBOX_ENVELOPE=1 MAILBOX_ACK_OVERDUE=0
    source "$program"; set +e; ack_overdue | cut -d' ' -f1 )"
is    "  nor is it overdue, as one is that nobody took"        "$(grep -xF -e "$anew" -e "$alone" <<<"$late")" "$alone"

no() { local out rc; out="$(mb "$@")"; rc=$?; [[ "$rc" == 1 && "$out" == *"$words"* ]]; }    # words=... <who> <arguments>: refused, and why
check "another word is refused"                               "$(words="usage: mailbox ack" no b ack "$three" gone; echo $?)"
check "  two words for the agent too"                         "$(words="--agent takes one word" no b ack "$three" left --agent "very busy"; echo $?)"
check "  a letter that we sent too"                           "$(words="no letter to us" no a ack "$three" read; echo $?)"
envelope=""
check "  and all with the switch off"                         "$(words="only with MAILBOX_ENVELOPE=1" no b ack "$three" read; echo $?)"
}

# --- run ------------------------------------------------------------------------------------------------
declare -A RUNS
# MAILBOX_RETRY is the program's own: `away` comes after three times that without a word, and at 2 s a busy machine alone is enough for it.
up() { # <who> [SETTING=value ...]: its `run`. Its lines: $T/<who>.lines
    local n="$1"; shift
    env MAILBOX_RETRY=5 MAILBOX_PULSE=4 MAILBOX_ASK_AFTER=600 "$@" AVATAR_ROOT="$T/$n" NOSTR_MAILBOX_NSEC="${K[$n]}" NOSTR_MAILBOX_RELAY="$via" \
        MAILBOX_ENVELOPE=1 "$program" run >> "$T/$n.lines" 2>> "$T/$n.err" </dev/null & RUNS[$n]=$!; PIDS+=( $! ); }
down() { # <who> [signal] -> its exit
    local rc=0 there=1
    kill "-${2:-TERM}" "${RUNS[$1]}" 2>/dev/null || there=0
    wait "${RUNS[$1]}" 2>/dev/null || rc=$?
    (( there )) || { check "the \`run\` of $1 was still there, not ended with $rc" 1; tail -n 5 "$T/$1.err"; }
    return "$rc"; }
lines() { jq -c "select($2) | ${3:-.}" "$T/$1.lines" 2>/dev/null; }                # <who> <which> [what of them]
seen() { # <who> <which> [seconds]: waits until it has such a line
    local end=$((SECONDS + ${3:-${SEEN:-60}}))
    until [[ -n "$(lines "$1" "$2")" ]]; do (( SECONDS < end )) || return 1; sleep 0.1; done; }
noted() { # <who> <key>: waits until its `run` is done with it, line or not
    local end=$((SECONDS + ${SEEN:-60}))
    until grep -qxF -- "$2" "$T/$1/mail/.run/said" 2>/dev/null; do (( SECONDS < end )) || return 1; sleep 0.1; done; }
naks() { pgrep -f -- "nak req --auth --stream .*p=${P[$1]}"; }                     # <who> -> its streams
twice() { # <who> -> how many lines came that were there already. Those of its relays have only their time to tell them apart
    jq -sc 'length - (map([.line, .way, .id, .n] + (if .line == "relay" then [.at] else [] end)) | unique | length)' "$T/$1.lines"; }

part_run() {
check "with the switch off it is refused"                     "$(out="$(AVATAR_ROOT="$T/a" NOSTR_MAILBOX_NSEC="${K[a]}" NOSTR_MAILBOX_RELAY="$via" MAILBOX_ENVELOPE="" timeout 20 "$program" run 2>&1)"; rc=$?; [[ "$rc" == 1 && "$out" == *"only with MAILBOX_ENVELOPE=1"* ]]; echo $?)"
big="$(jq -nc '{hello: ("x" * 6000), n: [1, null]}')"; plain=$'a word\n\nand another: {"no": '
envelope=""; old="$(sent "$(mb a send b "from before")")"; takes b "$old"; mb a fetch >/dev/null
late="$(sent "$(mb a send b "its ACK comes late")")"; takes b "$late"; envelope=1       # a has not fetched it: its `run` does
up b; one="$(sent "$(mb a send b --cont ANSWER "$big")")"; seen b '.line == "ack"'
is    "a letter of more than 4096 bytes: its object whole"    "$(lines b '.line == "letter"' '[.way, .to, .from, .id, .trace, .channel, .cont, .msg]')" \
      "[\"in\",\"b\",\"a\",\"$one\",\"$one\",\"nostr\",\"ANSWER\",$big]"
is    "  its signature, and its end"                          "$(lines b '.line == "letter"' '[.sig, .exp]')" \
      "$(raw "$one" "$ONE" | jq -c '[.sig, (.tags[] | select(.[0] == "expiration") | .[1] | tonumber)]')"
is    "  then the ACK for it"                                 "$(lines b true '[.line, .way, .id, .n, .state]' | tail -n +2)" "[\"ack\",\"out\",\"$one\",1,\"arrived\"]"
up a; seen a ".id == \"$one\" and .line == \"ack\""
is    "what a did before it ran has its lines too"            "$(lines a true '[.line, .way, .id, .state]')" "[\"letter\",\"out\",\"$one\",null]
[\"ack\",\"in\",\"$one\",\"arrived\"]"
two="$(sent "$(mb b reply "$one" "$plain")")"; seen a ".id == \"$two\""; seen b ".id == \"$two\""
is    "an answer by hand, no JSON: its text, and its cause"   "$(lines a ".id == \"$two\" and .line == \"letter\"" '[.way, .cause, .msg]')" "$(jq -nc --arg c "$one" --arg m "$plain" '["in", $c, $m]')"
check "  and b, beside whose \`run\` it was sent, has it too"  "$([[ "$(lines b ".id == \"$two\" and .line == \"letter\"" .way)" == '"out"' ]]; echo $?)"
mb b ack "$one" left --agent busy >/dev/null; seen a '.agent == "busy"'; seen b '.agent == "busy"'
is    "an ACK by hand: a line on both sides"                  "$(lines a '.agent == "busy"' '[.way, .id, .state]') $(lines b '.agent == "busy"' '[.way, .id, .state]')" \
      "[\"in\",\"$one\",\"left\"] [\"out\",\"$one\",\"left\"]"
forge b "$one" read 9 soon; rc=$?; seen a ".id == \"$one\" and .n == 9"
is    "an ACK whose end is no number: its line, without it"   "$rc $(lines a ".id == \"$one\" and .n == 9" '[.way, .state, .exp]')" '0 ["in","read",null]'
three="$(sent "$(mb a send b "[1, 2]")")"; seen b ".id == \"$three\""
is    "JSON, but no object: it stays a text"                  "$(lines b ".id == \"$three\" and .line == \"letter\"" .msg)" '"[1, 2]"'
is    "one from before the envelope: no line"                 "$([[ -n "$(file b . "$old")" ]]; echo $?) $(lines a ".id == \"$old\"" | wc -l) $(lines b ".id == \"$old\"" | wc -l)" "0 0 0"
noted a "got.$late-0"; mb b read "$late" >/dev/null; noted a "got.$late-1"; noted b "put.$late-1"
is    "  nor for its ACKs that come only now"                 "$(grep -c -- "$late-[01]$" "$T/a/mail/.run/said") $(lines a ".id == \"$late\"" | wc -l) $(lines b ".id == \"$late\"" | wc -l)" "2 0 0"
new="$(sent "$(mb a send c "to an older mailbox")")"; envelope=""; mb c fetch >/dev/null; envelope=1; noted a "got.$new-0"
is    "an ACK without a number, for a letter of now: its line" "$(lines a ".id == \"$new\" and .line == \"ack\"" '[.way, .from, .state, .n]')" '["in","c","arrived",null]'
out="$(AVATAR_ROOT="$T/b" NOSTR_MAILBOX_NSEC="${K[b]}" NOSTR_MAILBOX_RELAY="$via" MAILBOX_ENVELOPE=1 timeout 20 "$program" run 2>&1)"; rc=$?
check "a second one: exit 6, and why"                         "$([[ "$rc" == 6 && "$out" == *'another `mailbox run` is running for b'* ]]; echo $?)"
half="$( export AVATAR_ROOT="$T/c" NOSTR_MAILBOX_NSEC="${K[c]}" NOSTR_MAILBOX_RELAY="$via" MAILBOX_ENVELOPE=1
    source "$program"; set +e; RUN="$T/half"; mkdir -p "$RUN/in"; mkfifo "$RUN/wake"; exec {WAKE}<> "$RUN/wake"
    { printf '{"one'; sleep 6; printf ' line"}\n'; } | stream_read 0 none; cat "$RUN/in/"* )"
is    "a line that comes in two pieces is one"                "$half" '{"one line"}'
# Its stream's readers stand still meanwhile: they write whole lines into the same pipe, and one between the two pieces would be cut by this test alone.
readers="$(pgrep -P "${RUNS[b]}" -f 'mailbox run$')"; PIDS+=( $readers ); kill -STOP $readers
{ printf '0 '; sleep 3; printf 'end.1\n'; } > "$T/b/mail/.run/wake"; kill -CONT $readers; four="$(sent "$(mb a send b "after a cut line")")"
seen b ".id == \"$four\" and .line == \"ack\""
check "  the same between its own parts: it is still there"   "$(kill -0 "${RUNS[b]}" 2>/dev/null; echo $?)"
}

# --- beside a fetch by hand, ended, killed, and started again ------------------------------------------------
part_again() {
up b
( until [[ -e "$T/enough" ]]; do mb b fetch; done ) >/dev/null & by_hand=$!
for n in 1 2 3 4; do last="$(sent "$(mb a send b "beside $n")")"; done; seen b ".id == \"$last\" and .line == \"ack\""
: > "$T/enough"; wait "$by_hand"
beside="$(lines b '.line == "letter" and (.msg | tostring | startswith("beside"))' .id | sort)"
is    "a fetch by hand beside it: each letter once"           "$(uniq <<<"$beside" | wc -l) $(wc -l <<<"$beside")" "4 4"
is    "  and one ACK for each"                                "$(lines b '.line == "ack" and .n == 1' .id | sort | grep -cxF -- "$beside") $(lines b ".line == \"ack\" and .n > 1" .id | wc -l)" "4 0"

# It stands still with a letter in its hands, and that one is taken and read by hand: taken once more, it would be there again as a new one.
# Not with a lock in its hands: a fetch by hand would wait for that one for ever.
# Its stream can be down at that moment, and it alone begins a new one: then it goes on until it has that letter, and stops once more for another.
for n in 1 2 3; do
    for _ in $(seq 200); do
        kill -STOP "${RUNS[b]}"; flock -n "$T/b/mail/.run/claim" true && flock -n "$T/b/mail/.Acks/out/.lock" true && break
        kill -CONT "${RUNS[b]}"; sleep 0.05
    done
    still="$(sent "$(mb a send b "while it stands still")")"
    for _ in $(seq 300); do grep -rqs "$still" "$T/b/mail/.run/in" && break; sleep 0.1; done
    before="$(grep -rls "$still" "$T/b/mail/.run/in" | wc -l)"; (( before || n == 3 )) && break
    kill -CONT "${RUNS[b]}"; seen b ".id == \"$still\" and .line == \"ack\""
done
{ mb b fetch; mb b read "$still"; } >/dev/null; kill -CONT "${RUNS[b]}"
for _ in $(seq 300); do grep -rqs "$still" "$T/b/mail/.run/in" || break; sleep 0.1; done
is    "one that was taken by hand is not taken again"         "$before $(find "$T/b/mail/new" "$T/b/mail/cur" -name "*.$still.*" | wc -l)" "1 1"

for _ in $(seq 100); do naks b >/dev/null && break; sleep 0.1; done
before="$(naks b | wc -l)"; down b; rc=$?
is    "SIGTERM: exit 0, and no nak of it is left"             "$before $rc $(naks b | wc -l)" "1 0 0"
three="$(sent "$(mb a send b "while it does not run")")"; four="$(sent "$(mb b send a "by hand")")"
up b; seen b ".id == \"$three\" and .line == \"ack\""; seen b ".id == \"$four\""
is    "what happened while it did not run has its line"       "$(lines b ".line == \"letter\" and (.id == \"$three\" or .id == \"$four\")" .way | sort | xargs)" "in out"
is    "  and nothing came twice"                              "$(twice b) $(( $(wc -l < "$T/b.lines") >= 11 ))" "0 1"
down b KILL; rc=$?
for _ in $(seq 200); do naks b >/dev/null || break; sleep 0.1; done
is    "killed hard: its nak ends by itself"                   "$rc $(naks b | wc -l)" "137 0"
truncate -s -5 "$T/b/mail/.run/said"          # as if killed while it noted the last line
five="$(sent "$(mb a send b "after it")")"; up b; seen b ".id == \"$five\" and .line == \"ack\""
is    "  started again: only the line it had not noted, again" "$(twice b) $(lines b ".id == \"$five\"" .line | xargs)" "1 letter ack"

down b; six="$(sent "$(mb a send b "nobody takes its line")")"
AVATAR_ROOT="$T/b" NOSTR_MAILBOX_NSEC="${K[b]}" NOSTR_MAILBOX_RELAY="$via" MAILBOX_ENVELOPE=1 timeout 60 "$program" run 2>> "$T/b.err" </dev/null | :
rc="${PIPESTATUS[0]}"; up b; seen b ".id == \"$six\" and .line == \"ack\""
is    "nobody takes its lines: it ends, the next one says them" "$rc $(lines b ".id == \"$six\"" .line | xargs)" "1 letter ack"
is    "  and the line that came again came only that once"     "$(twice b)" "1"

aways() { lines b '.line == "relay" and .state == "away"' .at | wc -l; }
aways="$(aways)"; chmod a-w "$T/b/mail/tmp"; seven="$(sent "$(mb a send b "no room for it")")"
for _ in $(seq 300); do grep -q "could not write ${seven:0:8}" "$T/b.err" && break; sleep 0.1; done
before="$(lines b ".id == \"$seven\"" .line)"; chmod u+w "$T/b/mail/tmp"; seen b ".id == \"$seven\" and .line == \"ack\""
is    "no room on the disk: no word of it, then it comes"     "$before|$(lines b ".id == \"$seven\"" .line | xargs)" "|letter ack"
is    "  and its relay is not called away for it"             "$(aways)" "$aways"

# Somebody has the lock and stands still, as after Ctrl-Z. One that waits for it without a limit gets it only when the holder ends.
down b; claim="$T/b/mail/.run/claim"; mkdir "$T/scratch"
( exec 9<> "$claim"; flock 9; : > "$T/held"; exec sleep 150 ) & holder=$!; PIDS+=( "$holder" )
for _ in $(seq 100); do [[ -e "$T/held" ]] && break; sleep 0.1; done
eight="$(sent "$(mb a send b "behind the lock")")"
out="$(TMPDIR="$T/scratch" MAILBOX_RELAY_TIMEOUT=10 mb b fetch)"; rc=$?
is    "the lock stands still: \`fetch\` ends with 6, names it"  "$rc $(grep -c "the lock $claim " <<<"$out") $(file b . "$eight") $(ls "$T/scratch" | wc -l)" "6 1  0"
: > "$T/b.err"; aways="$(aways)"; up b
for _ in $(seq 300); do grep -q "the lock $claim;" "$T/b.err" && break; sleep 0.1; done
said="$(grep -c "the lock $claim;" "$T/b.err")"
via="$NOBODY"; nine="$(kept "$(mb b send a "beside it")")"; via="$ONE"; seen b ".id == \"$nine\"" 30
is    "  \`run\` says it and goes on: what it has goes out"   "$((said > 0)) $(lines b ".id == \"$nine\"" .way | head -1) $(( $(aways) - aways ))" '1 "out" 0'
down b; rc=$?; kill -0 "$holder" 2>/dev/null
is    "  and SIGTERM ends it, the lock still held"            "$? $rc" "0 0"
kill "$holder"; wait "$holder" 2>/dev/null; up b; seen b ".id == \"$eight\" and .line == \"ack\""
is    "  then it is taken in, once"                           "$(lines b ".id == \"$eight\"" .line | xargs)" "letter ack"
}

# --- what once got lost, stood still or was tried without a pause -----------------------------------------------
part_gaps() {
real="$(command -v nak)"; words() { lines "$1" '.line == "relay"' .state | xargs; }      # <who> -> what it said of its relays
told() { local _; for _ in $(seq 300); do grep -q -- "$2" "$T/$1.err" && return 0; sleep 0.1; done; return 1; }     # <who> <what>: waits until it says so on stderr
registry() { jq "$2" "$T/$1/tools/nostr-mailbox/registry.json" > "$T/registry" && mv "$T/registry" "$T/$1/tools/nostr-mailbox/registry.json"; }   # <who> <change>
looks; PATH="$T/look:$PATH" up a; up b; zero="$(sent "$(mb a send b "before")")"; seen a ".id == \"$zero\" and .line == \"ack\""

chmod a-w "$T/b/mail/.run/in"; one="$(sent "$(mb a send b "no room in .run/in")")"; told b "cannot be written into"
before="$(lines b ".id == \"$one\"" .line)"; chmod u+w "$T/b/mail/.run/in"; seen b ".id == \"$one\" and .line == \"ack\""
is    "no room for what comes out of a stream: it comes later" "$before|$(lines b ".id == \"$one\"" .line | xargs)|$(words b)" "|letter ack|"

chmod a-w "$T/a/mail/.Acks/tmp"; two="$(sent "$(mb a send b "no room for its ACK")")"; told a "/\.Acks/tmp/x\."
before="$(lines a ".id == \"$two\" and .line == \"ack\"" .line)"; chmod u+w "$T/a/mail/.Acks/tmp"; seen a ".id == \"$two\" and .line == \"ack\""
is    "no room for an ACK: it comes later"                    "$before|$(lines a ".id == \"$two\"" .line | xargs)|$(words a)" "|letter ack|"

# A relay has the letter, and `send` hears it only when a's `run` has verified the ACK, and 3 s later: the ACK is there before the letter is in .Sent.
mkdir "$T/slow"; cat > "$T/slow/nak" <<END
#!/usr/bin/env bash
[[ "\$1" == event && " \$* " == *" ws://"* ]] || exec "$real" "\$@"
ev="\$(cat)"; id="\$(jq -r .id <<<"\$ev")"; "$real" "\$@" <<<"\$ev"; rc=\$?
for _ in \$(seq 500); do grep -q "\$id" "$T/looked" && { sleep 3; echo "heard \$id" >> "$T/looked"; break; }; sleep 0.1; done
exit "\$rc"
END
chmod +x "$T/slow/nak"
three="$(sent "$(PATH="$T/slow:$PATH" MAILBOX_RELAY_TIMEOUT=90 mb a send b "archived late")")"; three="${three:-none}"
early="$(grep -cxF "heard $three" "$T/looked")"; seen a ".id == \"$three\" and .line == \"ack\""
is    "an ACK that is faster than \`send\`: it has its line"  "$early $(lines a ".id == \"$three\"" .line | sort | xargs)" "1 ack letter"

chmod a-w "$T/a/mail/.Sent/tmp"; via="$NOBODY"; four="$(kept "$(mb a send b "no room in .Sent")")"; via="$ONE"; told a "${four:-none} went out or was refused, but"; rc=$?
before="$(lines a ".id == \"$four\"" .line)"; chmod u+w "$T/a/mail/.Sent/tmp"; seen a ".id == \"$four\" and .line == \"ack\""
is    "one that went out cannot be archived: it says so"      "$rc|$before|$(lines a ".id == \"$four\"" .line | sort | xargs)" "0||ack letter"

known="$(jq -c .c "$T/b/tools/nostr-mailbox/registry.json")"; registry b 'del(.c)'
five="$(sent "$(mb c send b "from one it does not know yet")")"; told b "REJECTED ${five:0:8}: sender is not in the registry"; rc=$?
registry b ".c = $known"; seen b ".id == \"$five\" and .line == \"ack\""
is    "its sender comes into the registry: then it comes"     "$rc $(lines b ".id == \"$five\"" .line | xargs)" "0 letter ack"

# `run` stands still, .run/wake is full, and a reader waits in its write: a letter is in .run/in, and its name does not go into the pipe any more.
stuck() { # -> readers, held: how many letters came after the pipe was full
    local n id
    for n in 1 2 3; do      # a stream can be down just then, and only `run` begins a new one
        kill -STOP "${RUNS[b]}"; id="$(sent "$(mb a send b "it stands still")")"
        for _ in $(seq 150); do grep -rqs "$id" "$T/b/mail/.run/in" && break 2; sleep 0.1; done
        kill -CONT "${RUNS[b]}"; seen b ".id == \"$id\" and .line == \"ack\""
    done
    readers="$(pgrep -P "${RUNS[b]}" -f 'mailbox run$')"; PIDS+=( $readers )
    timeout 2 yes "0 x.0.0" > "$T/b/mail/.run/wake"; id="$(sent "$(mb a send b "behind a full pipe")")"
    for _ in $(seq 150); do grep -rqs "$id" "$T/b/mail/.run/in" && break; sleep 0.1; done
    held="$(grep -rls "$id" "$T/b/mail/.run/in" | wc -l)"; }
alive() { pgrep -f 'mailbox run$' | grep -cxF -- "$1"; }     # <pids, one on each line> -> how many of them. One that has ended and waits for its parent has no such name
stuck; kill -TERM "${RUNS[b]}"; kill -CONT "${RUNS[b]}"
for _ in $(seq 100); do (( $(alive "${RUNS[b]}") )) || break; sleep 0.1; done
is    "SIGTERM while a reader waits in its write: gone in 10 s" "$held $(wc -w <<<"$readers") $(alive "${RUNS[b]}") $(alive "$readers") $(naks b | wc -l)" "1 1 0 0 0"
kill -9 "${RUNS[b]}" $readers $(naks b) 2>/dev/null; wait "${RUNS[b]}" 2>/dev/null
up b; six="$(sent "$(mb a send b "once more")")"; seen b ".id == \"$six\" and .line == \"ack\""
stuck; kill -9 "${RUNS[b]}"; wait "${RUNS[b]}" 2>/dev/null
for _ in $(seq 200); do (( $(alive "$readers") + $(naks b | wc -l) )) || break; sleep 0.1; done
is    "  killed hard then: its reader and nak end by themselves" "$held $(wc -w <<<"$readers") $(alive "$readers") $(naks b | wc -l)" "1 1 0 0"
kill -9 $readers $(naks b) 2>/dev/null

# c reads only a relay that says nothing any more. Three letters for it went out before, and are asked about; three are in the outbox. One try in each
# round, for all of them, and MAILBOX_RETRY (5) after it. With a limit of our own, and with nak giving up before it.
down a; silent; quiet="ws://127.0.0.1:$(head -1 "$T/silent")"; via=""; reads a "$ONE" "$quiet"; registry a '.c.relays = ["r0"]'; open=()
for n in 1 2 3; do id="$(sent "$(mb a send c "sent before, $n")")"; [[ -z "$id" ]] || open+=( "$id" ); done; registry a '.c.relays = ["r1"]'
for n in 1 2 3; do MAILBOX_RELAY_TIMEOUT=2 mb a send c "for the silent relay, $n" >/dev/null; done; n="$(waiting a | wc -l)"
mkdir "$T/count"; cat > "$T/count/nak" <<END
#!/usr/bin/env bash
[[ "\$1" == event && " \$* " != *" -k "* && " \$* " == *" $quiet "* ]] || exec "$real" "\$@"
trap : INT; begun="\$(date +%s)"; "$real" "\$@"; rc=\$?; echo "\$begun \$(date +%s)" >> "$T/tries"; exit "\$rc"
END
chmod +x "$T/count/nak"
tries() { # [SETTING=value ...] -> 1: it was tried four times; and how many of them began sooner than 5 s after the end of the one before
    : > "$T/tries"; PATH="$T/count:$PATH" up a "$@"
    for _ in $(seq 900); do (( $(wc -l < "$T/tries") >= 4 )) && break; sleep 0.1; done; down a
    awk 'NR > 1 && $1 - last < 5 { quick++ } { last = $2 } END { print (NR >= 4), quick + 0 }' "$T/tries"; }
is    "a silent relay of two, three letters for it: one try in 5 s" "$n $(tries MAILBOX_RELAY_TIMEOUT=2)" "3 1 0"
is    "  the same when nak gives up before we do"             "$(tries)" "1 0"
is    "  and with three questions beside the letters"        "${#open[@]} $(tries MAILBOX_ASK_AFTER=1)" "3 1 0"
rm -f "$T/a/mail/.Outbox/cur/"*
is    "  and with the questions alone"                        "$(tries MAILBOX_ASK_AFTER=1)" "1 0"
for id in "${open[@]}"; do rm -f "$(file a .Sent "$id")"; done; rm "$T/a/tools/nostr-mailbox/relays.json"; via="$ONE"; registry a 'del(.c.relays)'

# b does not run any more. The end comes before the first question: ASK_AFTER is 600. A busy machine can need the whole time only to send it.
over() { # <who> -> id, end: a letter of a's for it that `run` has seen before its end
    local n
    for n in 15 40 80; do id="$(sent "$(mb a send "$1" --exp "$n" "soon over")")"; seen a ".id == \"$id\""
        end="$(lines a ".id == \"$id\" and .line == \"letter\"" .exp)"; (( $(date +%s) < ${end:-0} - 5 )) && return 0; done; return 1; }
said() { seen a ".line == \"nobody\" and .id == \"$id\"" 100; lines a ".line == \"nobody\" and .id == \"$id\"" "[.to, .at >= $end]" | xargs; }     # -> what it says of that one, and is it over
up a; over b; first="$id"
is    "its end comes before the first question: \`nobody\`"    "$(said)" "[b,true]"
down a; up a MAILBOX_ASK_AFTER=8 MAILBOX_ASK_TIMES=2; over c; registry a 'del(.c)'
is    "  the same for one who has left the registry"          "$(said)" "[c,true]"
is    "  and once for each"                                   "$(lines a ".line == \"nobody\" and (.id == \"$first\" or .id == \"$id\")" .id | wc -l)" "2"
}

# --- its relay goes and comes back --------------------------------------------------------------------------
part_away() {
words() { jq -sc 'map(select(.line == "relay") | .state)' "$T/$1.lines"; }         # <who> -> what it said of its relays
via=""; reads c "$ONE" "$TWO"; up c; via="$ONE"; up a; up b
zero="$(sent "$(mb a send b "before")")"; seen b ".id == \"$zero\""; seen a '.line == "ack"'
via="$TWO"; first="$(sent "$(mb b send c "through two")")"; seen c ".id == \"$first\""; via="$ONE"
kill "${PIDS[0]}"; wait "${PIDS[0]}" 2>/dev/null; seen a '.state == "away"'; seen b '.state == "away"'
is    "the relay goes: one word of it"                        "$(words a) $(words b)" '["away"] ["away"]'
via="$TWO"; second="$(sent "$(mb b send c "through two")")"; seen c ".id == \"$second\""; rc=$?; via="$ONE"
is    "one of two goes: no word, and the other one's come"    "$rc $(words c)" "0 []"
down b; up b
for n in 6 16 40; do     # on a busy machine the end can come before the letter is kept, and then `send` itself says no
    over="$(kept "$(mb a send b --exp "$n" "too late")")"; [[ -z "$over" ]] || break
done
large="$(kept "$(mb a send b "$(printf '%05000d' 0)")")"; meanwhile="$(kept "$(mb a send b "meanwhile")")"
seen a '.line == "not_sent"'
is    "over before the relay is back: a line, and why"        "$(lines a '.line == "not_sent"' '[.id, .to, .why]')" "[\"$over\",\"b\",\"its end came first; a relay that did not answer may have it\"]"
most=3000 relay one "$P1"
seen a ".line == \"not_sent\" and .id == \"$large\""
is    "back, and it says no to one: a line, and its words"    "$(lines a ".line == \"not_sent\" and .id == \"$large\"" '[.to, (.why | contains("event too large"))]')" '["b",true]'
refused="$(mb a send b "$(printf '%05000d' 0)")"; rc=$?
seen b ".id == \"$meanwhile\" and .line == \"ack\""; seen a ".id == \"$meanwhile\" and .line == \"ack\""
is    "one written meanwhile goes out and arrives, once"      "$(lines a ".id == \"$meanwhile\"" '[.line, .way]') $(lines b ".id == \"$meanwhile\"" '[.line, .way]')" \
      $'["letter","out"]\n["ack","in"] ["letter","in"]\n["ack","out"]'
check "  the outbox is empty"                                 "$([[ -z "$(waiting a)" ]]; echo $?)"
is    "one word that it is back, none at a start meanwhile"   "$(words a) $(words b)" '["away","back"] ["away","back"]'
is    "  and nothing that was there before comes again"       "$(twice a) $(twice b)" "0 0"
silent; down c; : > "$T/c.lines"; via="ws://127.0.0.1:$(head -1 "$T/silent")"; up c; seen c '.state == "away"'
is    "one that takes the connection and is silent: away"     "$(words c)" '["away"]'
is    "a \`send\` that heard the no itself: no line"          "$rc $(lines a '.line == "not_sent"' .id | wc -l)" "4 2"
# One that stands still closes nothing: only that no pulse comes out any more says it. So `away` is there before another stream is begun; that one
# cannot sign in, its nak gives up, and `away` comes then in any case. At each begin after the stop: how often was it said already?
mkdir "$T/still"; cat > "$T/still/nak" <<END
#!/usr/bin/env bash
[[ "\$1" == req && " \$* " == *" --stream "* && -d "$T/stopped" ]] && grep -c '"away"' "$T/c.lines" >> "$T/anew"
exec "$(command -v nak)" "\$@"
END
chmod +x "$T/still/nak"
down c; : > "$T/c.lines"; via="$TWO"; PATH="$T/still:$PATH" up c; via="$ONE"; seen c '.state == "back"'
kill -STOP "${PIDS[1]}"; mkdir "$T/stopped"; seen c '.state == "away"'
for _ in $(seq 300); do [[ -s "$T/anew" ]] && break; sleep 0.1; done; still="$(words c) $(head -n 1 "$T/anew")"; kill -CONT "${PIDS[1]}"
is    "one that was there and stands still: away, at once"    "$still" '["back","away"] 1'
# Now and then nak misses the sign-in at its start and asks only for what is signed from then on. Here the first stream does so on purpose.
down b; via="$ONE"; stored="$(sent "$(mb a send b "waits at the relay")")"
mkdir "$T/bin"; cat > "$T/bin/nak" <<END
#!/usr/bin/env bash
[[ "\$1" == req && " \$* " == *" --stream "* ]] && mkdir "$T/skipped" 2>/dev/null && { shift; set -- req --since "\$((\$(date +%s) + 1))" "\$@"; }
exec "$(command -v nak)" "\$@"
END
chmod +x "$T/bin/nak"
while :; do NOSTR_SECRET_KEY="${K[a]}" timeout 15 nak event --auth -k 23838 --tag "p=${P[b]}" -c "" "$ONE" </dev/null >/dev/null 2>&1; sleep 0.5; done & live=$!; PIDS+=( "$live" )
PATH="$T/bin:$PATH" up b; seen b ".id == \"$stored\""; rc=$?; kill "$live"
is    "a stream that skips what was stored, live ones come: it is begun anew" "$rc $([[ -d "$T/skipped" ]]; echo $?)" "0 0"
is    "  and its relay was not away"                         "$(words b)" '["away","back"]'
}

# --- what `run` itself needs is no silence of a relay ------------------------------------------------------------
# A pulse of it is on its way when a letter comes that takes it longer than a relay may be silent, and comes out meanwhile. Then nothing comes but
# its pulses, longer than that too. It is the second pulse: letters of an earlier try come out of a new stream and answer the first one.
# Now and then nak misses the sign-in, and a stream may be begun anew: tried again. A try counts only if that pulse went out during the work.
part_long() {
mkdir "$T/long"; cat > "$T/long/nak" <<END
#!/usr/bin/env bash
[[ "\$1" == req && " \$* " == *" --stream "* ]] && echo begun >> "$T/begun"
[[ "\$1" == event && " \$* " == *" 23838 "* ]] && ! mkdir "$T/first" 2>/dev/null && mkdir "$T/held" 2>/dev/null &&
    { until [[ -d "$T/slept" ]]; do sleep 0.1; done; sleep 1; mkdir "$T/went"; }
[[ "\$1" == verify && -d "$T/held" ]] && mkdir "$T/slept" 2>/dev/null && sleep 18
exec "$(command -v nak)" "\$@"
END
chmod +x "$T/long/nak"
for try in 1 2 3; do
    (( try == 1 )) || down b
    quiet=""; rm -rf "$T/first" "$T/held" "$T/slept" "$T/went" "$T/begun"; PATH="$T/long:$PATH" up b
    for _ in $(seq 300); do [[ -d "$T/held" ]] && break; sleep 0.1; done
    long="$(sent "$(mb a send b "takes long")")"; seen b ".id == \"$long\" and .line == \"ack\""
    next="$(sent "$(mb a send b "the next one")")"; seen b ".id == \"$next\""; rc=$?
    n="$(wc -l < "$T/begun")"; [[ "$rc $n" == "0 1" && -d "$T/went" ]] || continue
    sleep 18; quiet="$(wc -l < "$T/begun")"; [[ "$quiet" != 1 ]] || break
done
is    "\`run\` itself needs long: its stream is not begun anew" "$rc $n $([[ -d "$T/went" ]]; echo $?)" "0 1 0"
is    "  nor while nothing comes but its pulses"              "$quiet" "1"
echo  "        (at try $try)"
}

# --- how it stands with a letter --------------------------------------------------------------------------------
part_asks() {
ask() { local _; for _ in 1 2 3; do        # <by> <whom> <letter>
    NOSTR_SECRET_KEY="${K[$1]}" timeout 15 nak event --auth -k 23838 --tag "e=$3" --tag "p=${P[$2]}" -c "" "$ONE" </dev/null >/dev/null 2>&1 && return 0; done; return 1; }
asked() { jq -c "select(.pubkey == \"${P[$1]}\" and any(.tags[]; . == [\"e\", \"$2\"])) | .id" "$T/asked" | wc -l; }     # <by> <letter> -> how often b was asked
nothing="$(printf '0%.0s' {1..64})"; : > "$T/asked"
for _ in 1 2 3 4 5; do          # who listens beside b; now and then nak does not sign in
    NOSTR_SECRET_KEY="${K[b]}" nak req --auth --stream -k 23838 --tag "p=${P[b]}" "$ONE" >> "$T/asked" 2>/dev/null </dev/null & listens=$!
    for _ in 1 2 3 4 5; do ask c b "$nothing"; [[ -s "$T/asked" ]] && break 2; sleep 0.2; done
    kill "$listens"; done; PIDS+=( "$listens" )

up a MAILBOX_ASK_AFTER=2 MAILBOX_ASK_TIMES=2 MAILBOX_ASK_OPEN=3
one="$(sent "$(mb a send b "text")")"; two="$(sent "$(mb a send b --cont ANSWER "a question")")"
seen a ".line == \"nobody\" and .id == \"$one\""; before="$(asked a "$one")"; seen a ".line == \"nobody\" and .id == \"$two\""
is    "nobody says a word: asked twice, then a line"          "$before $(lines a ".line == \"nobody\" and .id == \"$one\"" .to)" '2 "b"'
down a; before="$(asked a "$two")"; up a MAILBOX_ASK_AFTER=60 MAILBOX_ASK_TIMES=2 MAILBOX_ASK_OPEN=3
for _ in $(seq 200); do (( $(asked a "$two") > before )) && break; sleep 0.1; done
is    "  a starts anew: it does not say it again"             "$(asked a "$one") $(lines a '.line == "nobody"' .id | wc -l)" "2 2"
up b; seen a ".line == \"ack\" and .id == \"$one\""; seen a ".line == \"ack\" and .id == \"$two\" and .n >= 3"
quick="$(sent "$(mb a send b "heard at once")")"; later="$(sent "$(mb a send c "nobody listens")")"
is    "then b starts: it arrives, and is asked about no more" "$(asked a "$one") $(lines a ".line == \"ack\" and .id == \"$one\"" '[.n, .state]')" '2 [1,"arrived"]'
is    "one that waits for an answer: asked about again"       "$(lines a ".line == \"ack\" and .id == \"$two\" and .n <= 3" '[.n, .state]')" $'[1,"arrived"]\n[2,"arrived"]\n[3,"arrived"]'
first="$(lines a ".line == \"ack\" and .id == \"$two\" and .n == 1" .at)"; third="$(lines a ".line == \"ack\" and .id == \"$two\" and .n == 3" .at)"
check "  after ASK_OPEN each time, not after ASK_AFTER"       "$([[ -n "$first" && -n "$third" ]] && (( third - first < 60 )); echo $?)"
mb b ack "$two" left --agent busy >/dev/null; seen a '.agent == "busy"'; n="$(lines a '.agent == "busy"' .n | head -1)"
seen a ".id == \"$two\" and .n > ${n:-999}"
is    "  the last word once more, and how the agent stands"   "$(lines a ".id == \"$two\" and .n == $((${n:-0} + 1))" '[.state, .agent]')" '["left","busy"]'
mb b reply "$two" "an answer" >/dev/null; seen a ".cause == \"$two\""
for _ in $(seq 200); do [[ -e "$T/a/mail/.run/asked/$two" ]] || break; sleep 0.1; done
# A question by hand comes after all of a's own: once it is answered, those are too.
ask a b "$one"; seen b ".id == \"$one\" and .n == 2"; rc=$?
is    "its sender asks by hand: the next number"              "$rc $(lines b ".id == \"$one\" and .n == 2" '[.way, .to, .state]')" '0 ["out","a","arrived"]'
# While the answer waits for its number, a newer word gets one: the answer has to be that word.
# Seen by its `flock`: in a container /proc/locks hides a lock whose taker has ended, and all who wait for it.
waiting() { local p n=0; for p in $(pgrep -x flock); do [[ "/proc/$p/fd/9" -ef "$1" ]] && n=$((n+1)); done; echo "$n"; }
fresh="$(sent "$(mb a send b "a newer word")")"; seen b ".id == \"$fresh\" and .n == 1"; out="$T/b/mail/.Acks/out/$fresh"
for _ in $(seq 100); do [[ -e "$out-1.sent" ]] && break; sleep 0.1; done
lock="$T/b/mail/.Acks/out/.lock"; exec 7> "$lock"; flock 7; ask a b "$fresh"
for _ in $(seq 150); do (( $(waiting "$lock") )) && break; sleep 0.1; done
waits="$(waiting "$lock")"
jq -c '.tags |= map(if .[0] == "ack" then [.[0], "left"] elif .[0] == "n" then [.[0], "2"] else . end)' "$out-1.sent" > "$out-2.sent"; exec 7>&-
seen a ".id == \"$fresh\" and .n == 3"
is    "a newer word while the answer waits: that word"        "$waits $(lines a ".id == \"$fresh\" and .n == 3" .state)" '1 "left"'
for _ in $(seq 200); do (( $(asked a "$one") > 2 )) && break; sleep 0.1; done
before="$(asked a "$two") $(find "$T/b/mail/.Acks/out" -name "$two-*" | wc -l)"
ask c b "$two"; ask a b "$nothing"; ask a b "$one"; seen b ".id == \"$one\" and .n == 3"
is    "another one, or about a letter we do not have: none"   "$(asked c "$two") $(asked a "$nothing") $(find "$T/b/mail/.Acks/out" -name "$nothing-*" | wc -l) $(jq -r '.tags[] | select(.[0] == "p") | .[1]' "$T/b/mail/.Acks/out/"* | sort -u)" "1 1 0 ${P[a]}"
# No relay keeps a question: b has to listen again before it is asked.
down b; up b; there="$(sent "$(mb a send b "are you there")")"; seen b ".id == \"$there\""
ask a b "$one"; seen b ".id == \"$one\" and .n == 4"; rc=$?
is    "after a new start the number goes on"                  "$rc $(lines b ".id == \"$one\" and .line == \"ack\"" .n | xargs)" "0 1 2 3 4"
is    "the answer is there: a asks about it no more"          "$(asked a "$two") $(find "$T/b/mail/.Acks/out" -name "$two-*" | wc -l)" "$before"
forge b "$one" read 50; seen a '.n == 50'; forge b "$one" left 40; forge b "$one" left 60; seen a '.n == 60'
is    "a lower number that comes later: no line"              "$(lines a '.n > 30' .n | xargs)" "50 60"
is    "  and \`nobody\` was said once for each"               "$(lines a ".line == \"nobody\" and .id != \"$later\"" .id | sort | uniq -c | awk '{print $1}' | xargs)" "1 1"
# The one sent after it is asked about by now, so its own time has passed too.
for _ in $(seq 900); do [[ -e "$T/a/mail/.run/asked/$later" ]] && break; sleep 0.1; done
n="$(asked a "$quick")"; (( n )) && n+=" $(lines a ".id == \"$quick\"" '[.line, .at]' | xargs)"      # was its ACK slow, or was it asked about after it?
is    "one that arrived at once: not asked about"             "${#quick} $([[ -e "$T/a/mail/.run/asked/$later" ]]; echo $?) $n" "64 0 0"
}

"part_$1"
echo ""
(( fails )) && { echo "$fails FAILED"; exit 1; }
echo "all good"
