#!/usr/bin/env bash
# tests/fetch-since.sh -- a fetch asks each relay only for what is newer than its
# last good read of it, and reads everything when it has to.
#
# Relay-free: nak_relay is replaced after sourcing, so the arguments of each call
# ARE the observation. One line per call in $work/calls: "<kind> <url> <since or
# ->". It returns no events, except what a case puts in $work/feed.<kind>.<relay
# name>, which that relay then serves on every read.
#
# Run: tests/fetch-since.sh   (exits non-zero if any case fails)
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
mailbox="$here/../mailbox"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

A_SEC="$(nak key generate)"; A="$(printf %s "$A_SEC" | nak key public)"
B="$(nak key generate | nak key public)"
cat > "$work/registry.json" <<JSON
{ "tester": { "npub": "npub1tester", "pubkey_hex": "$A" } }
JSON
cat > "$work/relays.json" <<JSON
{ "relays": [ { "name": "local",  "url": "ws://local:1" },
              { "name": "public", "url": "wss://public:1" } ] }
JSON

export MAILBOX_AVATAR=tester MAILBOX_REGISTRY="$work/registry.json" MAILBOX_ROOT="$work/mail"
export MAILBOX_RELAYS="$work/relays.json" NOSTR_MAILBOX_NSEC="$A_SEC" TMPDIR="$work"
unset NOSTR_MAILBOX_RELAY

fails=0
is() { # <expected> <got> <label>
    if [[ "$1" == "$2" ]]; then printf 'ok: %s\n' "$3"
    else printf 'FAIL: %s -- expected %q, got %q\n' "$3" "$1" "$2"; fails=$((fails+1)); fi
}

# shellcheck disable=SC1090
source "$mailbox" >/dev/null

DOWN=""
nak_relay() { # req -k <kind> --tag p=<key> [--since <epoch>] <url>
    local url="${*: -1}" kind="$3" since=-
    [[ "$*" == *" --since "* ]] && since="$(sed 's/.* --since \([0-9]*\) .*/\1/' <<<"$*")"
    echo "$kind $url $since" >> "$work/calls"
    [[ " $DOWN " != *" $url "* ]] || return 3
    local name=public; [[ "$url" == *local* ]] && name=local
    [[ ! -f "$work/feed.$kind.$name" ]] || cat "$work/feed.$kind.$name"
}
nak_verify() { local e; e="$(cat)"; [[ "$e" != *'"sig":"bad"'* ]]; }   # a signature is "bad" or fine
nak_ack() { printf '%s %s\n' "$1" "$3" >> "$work/acked"; echo '{}'; }
marks="$work/mail/.fetch/marks"
fetch() { : > "$work/calls"; rc=0; out="$( cmd_fetch "$@" 2>&1 )" || rc=$?; }   # in a subshell, errexit off, as the watcher runs it
sinces() { cut -d' ' -f3 "$work/calls" | sort -u | tr '\n' ' ' | sed 's/ $//'; }
set_marks() { # <epoch> -- every kind and relay last read then
    printf '%s\t%s\t%s\n' 3838 ws://local:1 "$1" 3838 wss://public:1 "$1" 7 ws://local:1 "$1" 7 wss://public:1 "$1" > "$marks"
}
mark() { awk -F'\t' -v k="$1" -v u="$2" '$1 == k && $2 == u { print $3 }' "$marks"; }

# ── the first fetch reads everything, and remembers ──────────────────────────
fetch
is "4 -" "$(wc -l < "$work/calls" | tr -d ' ') $(sinces)" "first fetch: both kinds from both relays, no since"
[[ "$out" == *", full read"* ]] && is 1 1 "and it says it was a full read" || is 1 0 "and it says it was a full read"
is 4 "$(wc -l < "$marks" | tr -d ' ')" "one mark per kind and relay"
is "" "$(ls "$work" | grep mailbox- || true)" "no temporary file is left behind"

# ── the next one asks only for what is newer ─────────────────────────────────
set_marks 1000000
fetch
is "$((1000000 - FETCH_OVERLAP))" "$(sinces)" "second fetch: every call asks since the mark, less the overlap"
[[ "$out" != *"full read"* ]] && is 1 1 "and does not call itself a full read" || is 1 0 "and does not call itself a full read"
[[ "$(mark 3838 ws://local:1)" -gt 1000000 && "$(mark 7 wss://public:1)" -gt 1000000 ]] \
    && is 1 1 "the marks move forward" || is 1 0 "the marks move forward"

# ── a mark moves only for a relay that was read ──────────────────────────────
set_marks 1000000; DOWN="ws://local:1"
fetch
is "1000000 1000000" "$(mark 3838 ws://local:1) $(mark 7 ws://local:1)" "a relay that was down keeps its old mark"
[[ "$(mark 3838 wss://public:1)" -gt 1000000 ]] && is 1 1 "the one that answered moves on" || is 1 0 "the one that answered moves on"

set_marks 1000000; DOWN="ws://local:1 wss://public:1"; rc=0
( cmd_fetch ) >/dev/null 2>&1 || rc=$?
is "4 1000000" "$rc $(mark 3838 wss://public:1)" "a fetch that failed moves no mark"
is "" "$(ls "$work" | grep mailbox- || true)" "and leaves no temporary file"
DOWN=""

# A fetch that dies between reading and claiming must not have marked the read.
set_marks 1000000
( held_load() { exit 9; }; cmd_fetch ) >/dev/null 2>&1 || true
is 1000000 "$(mark 3838 ws://local:1)" "a fetch that died before the end moves no mark"
( ack_claim() { return 9; }; cmd_fetch ) >/dev/null 2>&1 || true
is "1000000 1000000" "$(mark 3838 ws://local:1) $(mark 7 ws://local:1)" "nor does one whose acks could not be claimed"

# ── when everything is read again ────────────────────────────────────────────
set_marks 1000000
fetch --full
is "-" "$(sinces)" "fetch --full: no since"

set_marks 1000000; DOWN="ws://local:1"
fetch --full
is "" "$(mark 3838 ws://local:1)" "a full read drops the mark of a relay it could not reach"
DOWN=""
fetch
is "3838 ws://local:1 -" "$(grep '^3838 ws://local:1 ' "$work/calls")" "so that relay is read in full the next time"
[[ "$(grep '^3838 wss://public:1 ' "$work/calls" | cut -d' ' -f3)" != - ]] \
    && is 1 1 "while the other is asked since its mark" || is 1 0 "while the other is asked since its mark"

set_marks 1000000
jq --arg k "$B" '. + {"newcomer": {"npub": "npub1new", "pubkey_hex": $k}}' "$work/registry.json" > "$work/r.tmp" \
    && mv "$work/r.tmp" "$work/registry.json"
fetch
is "-" "$(sinces)" "registry.json changed: everything is read again"
fetch
[[ "$(sinces)" != - ]] && is 1 1 "once; the fetch after that asks since the marks" || is 1 0 "once; the fetch after that asks since the marks"

set_marks 1000000; touch -d '25 hours ago' "$work/mail/.fetch/full"
fetch
is "-" "$(sinces)" "last full read a day old: everything is read again"

set_marks 1000000; rm -f "$marks"
fetch
is "-" "$(sinces)" "marks deleted: everything is read again, nothing breaks"

rc=0; ( cmd_fetch --everything ) >/dev/null 2>&1 || rc=$?
is 1 "$rc" "an unknown argument is refused"

# ── the marks are per kind, and the daily full read stays daily ──────────────
printf '%s\t%s\t%s\n' 3838 ws://local:1 1000000 3838 wss://public:1 1000000 7 ws://local:1 2000000 7 wss://public:1 2000000 > "$marks"
fetch
is "3838 $((1000000 - FETCH_OVERLAP)) 7 $((2000000 - FETCH_OVERLAP))" "$(cut -d' ' -f1,3 "$work/calls" | sort -u | tr '\n' ' ' | sed 's/ $//')" \
    "each kind is asked since its own mark"

set_marks 1000000; touch -d '2 hours ago' "$work/mail/.fetch/full"; was="$(stat -c %Y "$work/mail/.fetch/full")"
fetch
is "$was" "$(stat -c %Y "$work/mail/.fetch/full")" "a since-fetch leaves the time of the last full read alone"

is '*' "$(cat "$work/mail/.fetch/.gitignore")" ".fetch ignores itself in a tracked Maildir"

# A registry that changes while a full read runs was not read with: read again.
set_marks 1000000
( ack_claim() { jq '. + {"late": {"npub": "npub1late", "pubkey_hex": "00"}}' "$work/registry.json" > "$work/r.tmp" \
                    && mv "$work/r.tmp" "$work/registry.json"; printf 0; }; cmd_fetch --full ) >/dev/null 2>&1
fetch
is "-" "$(sinces)" "registry.json changed during a full read: the next fetch reads everything"

# ── events: claimed once, and only when they reached the disk ────────────────
# Mail comes from a second avatar (nobody sends itself a receipt); the acks are
# the tester's own, about a message it sent to itself.
O_SEC="$(nak key generate)"; O="$(printf %s "$O_SEC" | nak key public)"
jq --arg k "$O" '. + {"other": {"npub": "npub1other", "pubkey_hex": $k}}' "$work/registry.json" > "$work/r.tmp" \
    && mv "$work/r.tmp" "$work/registry.json"
msg() { # <id> [ack] -> a message event as a relay serves it
    local tags='[["p",$p],["encrypted","nip44"]]'
    [[ "${2:-}" == ack ]] && tags='[["p",$p],["encrypted","nip44"],["ack","request"]]'
    jq -nc --arg a "$O" --arg p "$A" --arg c "$CT" --arg i "$1" \
        "{id: \$i, created_at: 1788400000, kind: 3838, sig: \"sig\", pubkey: \$a, content: \$c, tags: $tags}"
}
ackev() { # <id> <message-id> [sig] -> an ack event from the tester about that message
    jq -nc --arg p "$A" --arg i "$1" --arg e "$2" --arg s "${3:-sig}" \
        '{id: $i, created_at: 1788400100, kind: 7, sig: $s, pubkey: $p, content: "+",
          tags: [["e",$e],["p",$p],["k","3838"],["ack","delivered"]]}'
}
CT="$( NOSTR_SECRET_KEY="$O_SEC" MY_HEX="$O"; seal "$A" "a subject" "a body" )"
acked() { cat "$work/acked" 2>/dev/null || true; }
in_new() { find "$work/mail/new" -type f -name "*.$1.*" | wc -l | tr -d ' '; }
ack_files() { find "$work/mail/.Acks/cur" -type f -name "*.$1.*" | wc -l | tr -d ' '; }
no_feed() { rm -f "$work"/feed.*; : > "$work/acked"; }

# The same message on both relays is one message; fetched again, it is held.
no_feed; msg m-both ack > "$work/feed.3838.local"; cp "$work/feed.3838.local" "$work/feed.3838.public"
fetch
[[ "$out" == *"claimed 1 new, skipped 1 already held"* ]] && is 1 1 "one id on both relays is claimed once" || is 1 0 "one id on both relays is claimed once: $out"
is "1 m-both delivered" "$(in_new m-both) $(acked)" "delivered once and acked once"
fetch
[[ "$out" == *"claimed 0 new, skipped 2 already held"* ]] && is 1 1 "a held message is skipped by the next fetch" || is 1 0 "a held message is skipped by the next fetch: $out"
is "1 m-both delivered" "$(in_new m-both) $(acked)" "not delivered again, not acked again"
# Read mail sits in cur/, and is held there too: inside the overlap the relay sends it with every fetch.
mkdir -p "$work/mail/cur"; for f in "$work/mail/new"/*.m-both.*; do mv "$f" "$work/mail/cur/${f##*/}:2,S"; done   # as `mailbox read` leaves it
fetch
[[ "$out" == *"claimed 0 new, skipped 2 already held"* ]] && is 1 1 "a message moved to cur/ is still held" || is 1 0 "a message moved to cur/ is still held: $out"
is "0 m-both delivered" "$(in_new m-both) $(acked)" "not delivered into new/ again, not acked again"

# Mail that could not be written is not claimed, not acked, and asked for again.
no_feed; msg m-late ack > "$work/feed.3838.local"
set_marks 1000000; chmod a-w "$work/mail/new"
fetch
chmod u+w "$work/mail/new"
is "1 0 " "$rc $(in_new m-late) $(acked)" "a delivery that failed: the fetch fails, nothing claimed, no ack"
[[ "$out" == *"claimed 0 new"*"a write FAILED"* ]] && is 1 1 "and the last line says so" || is 1 0 "and the last line says so: $out"
is "1000000 1000000" "$(mark 3838 ws://local:1) $(mark 7 wss://public:1)" "and no mark moves"
fetch
is "0 1 m-late delivered" "$rc $(in_new m-late) $(acked)" "the next fetch claims it, though the failed one left a file in tmp/"
[[ "$(mark 3838 ws://local:1)" -gt 1000000 ]] && is 1 1 "and then the marks move" || is 1 0 "and then the marks move"

# Acks. The message they are about: one this avatar sent to itself.
printf 'To: tester <npub1tester>\nSubject: s\n\nb\n' > "$work/mail/.Sent/cur/1788400000.sent-one.tester"

no_feed; ackev ak-both sent-one > "$work/feed.7.local"; cp "$work/feed.7.local" "$work/feed.7.public"
fetch
[[ "$out" == *", 1 ack(s) for mail you sent"* ]] && is 1 1 "one ack on both relays is claimed once" || is 1 0 "one ack on both relays is claimed once: $out"

# A relay's bad copy of an ack must not hide the good copy another relay holds.
no_feed; ackev ak-bad sent-one bad > "$work/feed.7.local"; ackev ak-bad sent-one > "$work/feed.7.public"
fetch
is 1 "$(ack_files ak-bad)" "an ack that fails to verify from one relay is claimed from the other"

no_feed; ackev ak-late sent-one > "$work/feed.7.public"
set_marks 1000000; chmod a-w "$work/mail/.Acks/cur"
fetch
chmod u+w "$work/mail/.Acks/cur"
is "1 0" "$rc $(ack_files ak-late)" "an ack that could not be written: the fetch fails, the ack is not held"
is "1000000 1000000" "$(mark 3838 ws://local:1) $(mark 7 wss://public:1)" "and no mark moves, for mail or for acks"
fetch
is "0 1" "$rc $(ack_files ak-late)" "the next fetch claims it"
no_feed

# ── outside a fetch, a read is a full read ───────────────────────────────────
set_marks 1000000; : > "$work/calls"; nak_fetch >/dev/null
is "-" "$(sinces)" "nak_fetch on its own asks for everything"

echo ""
(( fails == 0 )) && echo "all fetch-since cases pass" || { echo "$fails case(s) failed"; exit 1; }
