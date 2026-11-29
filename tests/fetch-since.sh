#!/usr/bin/env bash
# tests/fetch-since.sh -- a fetch asks each relay only for what is newer than its
# last good read of it, and reads everything when it has to.
#
# Relay-free: nak_relay is replaced after sourcing and returns no events, so the
# arguments of each call ARE the observation. One line per call in $work/calls:
# "<kind> <url> <since or ->".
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
}
marks="$work/mail/.fetch/marks"
fetch() { : > "$work/calls"; out="$( cmd_fetch "$@" 2>&1 )"; }      # in a subshell, as the watcher runs it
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
is 1000000 "$(mark 7 ws://local:1)" "nor does one whose acks could not be claimed"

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

# ── outside a fetch, a read is a full read ───────────────────────────────────
set_marks 1000000; : > "$work/calls"; nak_fetch >/dev/null
is "-" "$(sinces)" "nak_fetch on its own asks for everything"

echo ""
(( fails == 0 )) && echo "all fetch-since cases pass" || { echo "$fails case(s) failed"; exit 1; }
