#!/usr/bin/env bash
# tests/missed-sign-in.sh -- `nak req` misses a relay's demand to sign in now and then:
# it prints nothing and ends with 0, as if there were no mail. Such a read is asked again.
#
# Relay-free: a `nak` of our own stands in front of the real one in PATH. It answers
# each `req` as nak does, and misses the sign-in as often as a case says. Everything
# above it, nak_relay too, runs as it ships; signing and encrypting is done by the real one.
#
# Run: tests/missed-sign-in.sh   (exits non-zero if any case fails)
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
mailbox="$here/../mailbox"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

A_SEC="$(nak key generate)"; A="$(printf %s "$A_SEC" | nak key public)"   # tester (us)
B_SEC="$(nak key generate)"; B="$(printf %s "$B_SEC" | nak key public)"   # other
cat > "$work/registry.json" <<JSON
{ "tester": { "npub": "npub1tester", "pubkey_hex": "$A" },
  "other":  { "npub": "npub1other",  "pubkey_hex": "$B" } }
JSON
export MAILBOX_AVATAR=tester MAILBOX_REGISTRY="$work/registry.json" MAILBOX_ROOT="$work/mail"
export NOSTR_MAILBOX_RELAY="ws://127.0.0.1:1" NOSTR_MAILBOX_NSEC="$A_SEC" TMPDIR="$work/tmp"

# What is asked for is the question's name: a kind, or "id" for one event by its id.
#   misses     how many reads of each question miss the sign-in
#   demands    there: the relay demands a sign-in
#   ends       the exit code of a read
#   has.<question>    what the relay has for it
#   asked.<question>  one line per read, written by the stand-in
mkdir -p "$work/bin" "$work/tmp"
cat > "$work/bin/nak" <<SH
#!/usr/bin/env bash
work="$work"
[[ "\$2" == --auth ]] || exec "$(command -v nak)" "\$@"
[[ "\$1" == req ]] || { cat >/dev/null; exit 0; }       # a relay takes whatever is published
what="\$4"; [[ "\$3" == -k ]] || what=id
echo x >> "\$work/asked.\$what"
echo "connecting to 127.0.0.1:1... ok." >&2
if [[ -f "\$work/demands" ]]; then
    (( \$(wc -l < "\$work/asked.\$what") > \$(< "\$work/misses") )) || exit 0
    echo "authenticating to ws://127.0.0.1:1 as 8dcdce20... " >&2
fi
[[ -f "\$work/has.\$what" ]] || exit "\$(< "\$work/ends")"
if [[ "\$*" =~ --since\ ([0-9]+) ]]; then jq -c --argjson s "\${BASH_REMATCH[1]}" 'select(.created_at >= \$s)' "\$work/has.\$what"
else cat "\$work/has.\$what"; fi
exit "\$(< "\$work/ends")"
SH
chmod +x "$work/bin/nak"
PATH="$work/bin:$PATH"

# shellcheck disable=SC1090
source "$mailbox" >/dev/null
md_init

fails=0
is() { # <expected> <got> <label>
    if [[ "$1" == "$2" ]]; then printf 'ok: %s\n' "$3"
    else printf 'FAIL: %s -- expected %q, got %q\n' "$3" "$1" "$2"; fails=$((fails+1)); fi
}
relay() { # <misses> <demands a sign-in: 1 or 0> [<exit code>]
    rm -f "$work"/{asked,has}.* "$work/demands"
    echo "$1" > "$work/misses"; echo "${3:-0}" > "$work/ends"
    (( ! $2 )) || : > "$work/demands"
}
asked() { cat "$work/asked.$1" 2>/dev/null | wc -l | tr -d ' '; }
read_it() { rc=0; got="$(nak_relay req -k 3838 --tag "p=$A" ws://127.0.0.1:1 2>"$work/err")" || rc=$?; }

# ── one read ─────────────────────────────────────────────────────────────────
relay 1 1; printf 'one\ntwo\n' > "$work/has.3838"; read_it
is "0 2 one two" "$rc $(asked 3838) $(tr '\n' ' ' <<<"$got" | sed 's/ $//')" "missed once: asked again, and what the relay has comes once"
is "2 1" "$(grep -c '^connecting' "$work/err") $(grep -c '^authenticating' "$work/err")" "nak's own lines are still shown, of both reads"

relay 2 1; echo one > "$work/has.3838"; read_it
is "0 3 one" "$rc $(asked 3838) $got" "missed twice: the third read brings it"

relay 9 1; echo one > "$work/has.3838"; read_it
is "0 3 " "$rc $(asked 3838) $got" "missed each time: three reads, no more"

relay 0 1; read_it
is "0 1 " "$rc $(asked 3838) $got" "signed in and nothing there: asked once"

relay 0 0; echo one > "$work/has.3838"; read_it
is "0 1 one" "$rc $(asked 3838) $got" "a relay that demands no sign-in, with mail: asked once, and it comes once"

relay 0 0; read_it
is "0 3 " "$rc $(asked 3838) $got" "a relay that demands no sign-in, without mail: three reads, and nothing is nothing"

relay 0 0 3; read_it
is "3 1" "$rc $(asked 3838)" "a read that failed is not asked again, and its exit code is kept"

is "" "$(ls "$work/tmp")" "no temporary file is left behind"

# ── fetch ────────────────────────────────────────────────────────────────────
ct="$( NOSTR_SECRET_KEY="$B_SEC" MY_HEX="$B"; seal "$A" "the subject" "the body" )"
letter="$(NOSTR_SECRET_KEY="$B_SEC" nak_sign -k 3838 --tag "p=$A" --tag "encrypted=nip44" -c "$ct")"
id="$(jq -r .id <<<"$letter")"

relay 1 1; printf '%s\n' "$letter" > "$work/has.3838"
rc=0; ( cmd_fetch ) >/dev/null 2>&1 || rc=$?
is "0 1" "$rc $(find "$work/mail" -path '*/new/*' -name "*.$id.*" | wc -l | tr -d ' ')" "fetch: the sign-in is missed once, and the letter is there"
is "2 2" "$(asked 3838) $(asked 7)" "fetch: the letters and the ACKs were both asked for again"

# ── a sign-in missed each time moves no mark ─────────────────────────────────
marks="$work/mail/.fetch/marks"
mark() { awk -F'\t' '$1 == 3838 { print $3 }' "$marks"; }
fetched() { rc=0; ( cmd_fetch ) >/dev/null 2>&1 || rc=$?; }
here_is() { find "$work/mail" -path '*/new/*' -name "*.$1.*" | wc -l | tr -d ' '; }

old="$(NOSTR_SECRET_KEY="$B_SEC" nak_sign -k 3838 --ts "$(( $(date +%s) - 172800 ))" --tag "p=$A" --tag "encrypted=nip44" -c "$ct")"
old_id="$(jq -r .id <<<"$old")"
rm -rf "$work/mail/.fetch"
relay 9 1; printf '%s\n' "$old" > "$work/has.3838"; fetched
is "0 0 " "$rc $(here_is "$old_id") $(mark)" "a full read misses it each time: no letter, and no mark"
relay 0 1; printf '%s\n' "$old" > "$work/has.3838"; fetched
is "0 1" "$rc $(here_is "$old_id")" "the next ordinary fetch brings the letter, two days old"
[[ "$(mark)" -gt 1000000 ]] && is 1 1 "and now there is a mark" || is 1 0 "and now there is a mark"

printf '3838\tws://127.0.0.1:1\t1000000\n' > "$marks"
relay 9 1; fetched
is "0 1000000" "$rc $(mark)" "an ordinary read misses it each time: the old mark stays"
relay 0 1; fetched
[[ "$(mark)" -gt 1000000 ]] && is 1 1 "signed in and nothing there: the mark moves" || is 1 0 "signed in and nothing there: the mark moves"

printf '3838\tws://127.0.0.1:1\t1000000\n' > "$marks"
relay 0 0; printf '%s\n' "$letter" > "$work/has.3838"; fetched
[[ "$(mark)" -gt 1000000 ]] && is 1 1 "a relay that demands no sign-in, with mail: the mark moves" || is 1 0 "a relay that demands no sign-in, with mail: the mark moves"

# ── delete: "no longer serves it" needs an answer ────────────────────────────
sent="$(printf 'c%.0s' $(seq 64))"
: > "$SENT/cur/1788400000.$sent.other:2,S"
relay 1 1; jq -c --arg id "$sent" '.id = $id' <<<"$letter" > "$work/has.id"
rc=0; out="$( ( cmd_delete "$sent" ) 2>&1 )" || rc=$?
is "1 1" "$rc $(grep -c 'STILL SERVES' <<<"$out")" "delete: the sign-in is missed once, and the letter that the relay still has is seen"

if (( fails == 0 )); then echo "all missed-sign-in cases passed"; else echo "$fails failed"; exit 1; fi
