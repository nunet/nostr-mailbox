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
nak_relay() { cat >/dev/null; printf '%b' "$SAY" >&2; return "$RC"; }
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

(( fails == 0 )) && echo "all ok" || { echo "$fails failed"; exit 1; }
