#!/usr/bin/env bash
# tests/nak-errors.sh -- when a relay refuses a write, send, ack and doctor show
# nak's own reason instead of throwing it away; the reason is made one plain line.
#
# Relay-free, like tests/relays.sh: nak_relay is replaced after sourcing by a stub
# that answers per URL, so nak_put and everything above it run as they ship.
#
# Run: tests/nak-errors.sh   (exits non-zero if any case fails)
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
mailbox="$here/../mailbox"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

A_SEC="$(nak key generate)"; A="$(printf %s "$A_SEC" | nak key public)"
B="$(nak key generate | nak key public)"

cat > "$work/registry.json" <<JSON
{ "tester": { "npub": "npub1tester", "pubkey_hex": "$A" },
  "other":  { "npub": "npub1other",  "pubkey_hex": "$B" } }
JSON
cat > "$work/relays.json" <<JSON
{ "relays": [ { "name": "local", "url": "ws://local:1", "note": "first" } ] }
JSON
export MAILBOX_AVATAR=tester MAILBOX_REGISTRY="$work/registry.json" MAILBOX_ROOT="$work/mail"
export MAILBOX_RELAYS="$work/relays.json" NOSTR_MAILBOX_NSEC="$A_SEC"
unset NOSTR_MAILBOX_RELAY

fails=0
ok()   { printf 'ok: %s\n' "$1"; }
fail() { printf 'FAIL: %s\n' "$1"; fails=$((fails+1)); }
has()    { if grep -qF -- "$2" <<<"$3"; then ok "$1"; else fail "$1 -- no '$2' in: $3"; fi; }
hasnt()  { if grep -qF -- "$2" <<<"$3"; then fail "$1 -- '$2' in: $3"; else ok "$1"; fi; }

source "$mailbox" >/dev/null

# The stub: what nak would print on stderr, and its exit, chosen by $SAY / $RC.
# Per relay URL, SAYS[url] / RCS[url] win over them.
declare -A SAYS=() RCS=()
nak_relay() { cat >/dev/null; local u="${*: -1}"; printf '%b' "${SAYS[$u]-$SAY}" >&2; return "${RCS[$u]-$RC}"; }
ESC=$'\033'

# ── send: publish_to ─────────────────────────────────────────────────────────
SAY='msg: blocked: pubkey not on the whitelist\n'; RC=1
rc=0; out="$(publish_to other '{}' 2>"$work/err")" || rc=$?; err="$(cat "$work/err")"
[[ "$rc" == "$RC_REFUSED" ]] && ok "send: a refusal is RC_REFUSED" || fail "send: rc $rc, want $RC_REFUSED"
has "send: the relay's reason is shown" "(nak exit 1): msg: blocked: pubkey not on the whitelist" "$err"
[[ -z "$out" ]] && ok "send: nothing on stdout when refused" || fail "send: stdout '$out'"

SAY="${ESC}[31mauth-required:${ESC}[0m bad\tline\r\nsecond\x07 line\n"; RC=1
publish_to other '{}' 2>"$work/err" >/dev/null || true; err="$(cat "$work/err")"
has "send: escapes and control characters out, one line" "(nak exit 1): auth-required: bad line second line" "$err"
[[ "$(grep -o "$ESC" <<<"$err" | wc -l)" == 2 ]] && ok "send: no escape sequence from nak (only warn's own two)" \
    || fail "send: an escape sequence from nak got through: $(cat -v <<<"$err")"
[[ "$(wc -l <<<"$err")" == 1 ]] && ok "send: the warning is one line" || fail "send: $(wc -l <<<"$err") lines"

SAY="$(printf 'x%.0s' $(seq 500))"; RC=1
publish_to other '{}' 2>"$work/err" >/dev/null || true; err="$(cat "$work/err")"
reason="${err#*(nak exit 1): }"; reason="${reason%%$'\n'*}"
[[ "${#reason}" == 300 ]] && ok "send: a long reason is cut at 300 chars" || fail "send: reason is ${#reason} chars"

SAY=''; RC=1
publish_to other '{}' 2>"$work/err" >/dev/null || true; err="$(cat "$work/err")"
has "send: no stderr, no reason" "(nak exit 1)" "$err"
hasnt "send: no stderr, no dangling colon" "(nak exit 1):" "$err"

SAY='mailbox: relay ws://local:1 did not answer\n'; RC=124
rc=0; publish_to other '{}' 2>"$work/err" >/dev/null || rc=$?; err="$(cat "$work/err")"
[[ "$rc" == "$RC_TIMEOUT" ]] && ok "send: a timeout is still RC_TIMEOUT" || fail "send: timeout rc $rc"
has "send: a timeout reads as before" "did not answer within ${MAILBOX_RELAY_TIMEOUT}s" "$err"

SAY='some nak chatter\n'; RC=0
rc=0; out="$(publish_to other '{}' 2>/dev/null)" || rc=$?
[[ "$rc" == 0 && "$out" == "ws://local:1" ]] && ok "send: on success stdout is the URL alone" \
    || fail "send: success gave rc $rc, stdout '$out'"

# ── ack: ack_publish ─────────────────────────────────────────────────────────
SAY='msg: blocked: acks not taken here\n'; RC=1
rc=0; ack_publish "$(printf 'a%.0s' $(seq 64))" "$B" delivered 2>"$work/err" || rc=$?; err="$(cat "$work/err")"
[[ "$rc" == 0 ]] && ok "ack: a failed receipt still returns 0" || fail "ack: rc $rc"
has "ack: the summary line carries the reason" "the receipt is not: " "$err"
has "ack: ... and it is nak's" "blocked: acks not taken here" "$err"

# ── doctor ───────────────────────────────────────────────────────────────────
SAY='msg: restricted: writes are closed\n'; RC=1
out="$(cmd_doctor 2>&1)" || true
has "doctor: NO PUBLISH carries the reason" \
    "NO PUBLISH: local refused the probe or could not be reached (nak exit 1): msg: restricted: writes are closed" "$out"

# ── whole escape sequences go, no debris (OSC 8 link, private CSI, ESC(0, OSC title)
SAY="a ${ESC}]8;;http://evil.example/\aclick${ESC}]8;;\a b ${ESC}[?25lhidden ${ESC}(0c ${ESC}]0;TITLE${ESC}\\\\ end\n"; RC=1
publish_to other '{}' 2>"$work/err" >/dev/null || true; err="$(cat "$work/err")"
has "send: OSC, private CSI and ESC( leave no debris" "(nak exit 1): a click b hidden c end" "$err"

# ── two relays ──────────────────────────────────────────────────────────────
RELAY_NAMES=(local public); RELAY_URLS=(ws://local:1 wss://public:1)
R1='publish to ws://local:1 failed: msg: blocked: acks not taken here'
R2='publish to wss://public:1 failed: msg: auth-required: we only accept authenticated users'
SAYS=([ws://local:1]="$R1\n" [wss://public:1]="$R2\n"); RCS=([ws://local:1]=1 [wss://public:1]=1)
ack_publish "$(printf 'a%.0s' $(seq 64))" "$B" delivered 2>"$work/err"; err="$(cat "$work/err")"
has "ack, two relays: the first reason whole" "ws://local:1: $R1" "$err"
has "ack, two relays: the second reason whole" "wss://public:1: $R2" "$err"
[[ "$(grep -o 'mailbox:' <<<"$err" | wc -l)" == 1 ]] && ok "ack, two relays: 'mailbox:' once" || fail "ack: $(cat -v <<<"$err")"
[[ "$(wc -l <<<"$err")" == 1 ]] && ok "ack, two relays: one line" || fail "ack: $(wc -l <<<"$err") lines"

RCS[ws://local:1]=124
ack_publish "$(printf 'a%.0s' $(seq 64))" "$B" read 2>"$work/err"; err="$(cat "$work/err")"
has "ack, first times out: it says so" "ws://local:1: did not answer within ${MAILBOX_RELAY_TIMEOUT}s" "$err"
has "ack, first times out: the second's reason" "wss://public:1: $R2" "$err"
hasnt "ack, first times out: nak_relay's own line not folded in" "relay ws://local:1 did not answer" "$err"

# A failed signing never reaches publish_to: the previous ack's reason must not show.
# Same shell (2>file, not a pipe), so PUBLISH_WHY still holds the ack above.
nak_sign_saved="$(declare -f nak_sign)"; nak_sign() { return 1; }
ack_publish "$(printf 'c%.0s' $(seq 64))" "$B" delivered 2>"$work/err"; err="$(cat "$work/err")"
grep -q 'the receipt is not$' <<<"$err" && ok "ack, signing fails: no stale reason from the last ack" \
    || fail "ack, signing fails: $(cat -v <<<"$err")"
eval "$nak_sign_saved"; unset nak_sign_saved

RCS=([ws://local:1]=1 [wss://public:1]=0)
publish_to other '{}' >/dev/null 2>&1
[[ -z "${PUBLISH_WHY-}" ]] && ok "send: a success leaves PUBLISH_WHY empty" || fail "PUBLISH_WHY: $PUBLISH_WHY"

# ── unsend: nak_delete ──────────────────────────────────────────────────────
rc=0; nak_delete "$(printf 'b%.0s' $(seq 64))" 2>"$work/err" || rc=$?; err="$(cat "$work/err")"
[[ "$rc" == 0 ]] && ok "delete: one relay took it -> 0" || fail "delete: rc $rc"
has "delete: the refusing relay's reason is shown" \
    "relay ws://local:1 refused the deletion or could not be reached (nak exit 1): $R1" "$err"
RCS[wss://public:1]=1
rc=0; nak_delete "$(printf 'b%.0s' $(seq 64))" 2>"$work/err" || rc=$?; err="$(cat "$work/err")"
[[ "$rc" != 0 ]] && ok "delete: none took it -> fails" || fail "delete: rc 0"
has "delete: the second reason too" "wss://public:1 refused the deletion or could not be reached (nak exit 1): $R2" "$err"

(( fails == 0 )) && echo "all ok" || { echo "$fails failed"; exit 1; }
