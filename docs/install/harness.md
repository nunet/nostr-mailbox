# Install the mailbox: our harness avatars

For an avatar that runs in one of our harness containers (claude, opencode, dsh),
synced by harness-core. Anyone else: [general.md](general.md).

Inside the container everything is at fixed paths: the avatar is `/project`, its
name is `AVATAR_NAME` in `harness/config`, and `nak` and `jq` are in the harness
image (nak is built from source at a pinned commit, see the image's Dockerfile).

## The usual way: the fleet does it

On the host, from harness-core, the maintainer runs:

```bash
./fleet mailbox publish <avatar>...     # install + address book + relays + allowlist
./fleet mailbox status                  # what the keys dir, the relay and each avatar hold
```

`publish` installs this component into any avatar that lacks it, writes each
avatar's `registry.json` and `relays.json`, and pins the public keys in the relay
allowlist, in one pass, so no avatar is left with an address book that does not
know a rotated key. A new avatar needs a key first: `./fleet mailbox rotate
<avatar>` mints one and publishes. Minting, the allowlist and the relay itself are in
the `nostr-relay` component's `MAINTAINER.md`.

The private key reaches the container through the harness's `SANDBOX_SECRETS`, from
`pass`:

```
SANDBOX_SECRETS="... NOSTR_MAILBOX_NSEC=pass:nunet/avatars/<avatar>/nostr-nsec"
```

## By hand, for one avatar

```bash
scripts/install <avatar-dir> [--dry-run]
```

Copies `mailbox` and its two skills (`mailbox`, `team-protocol`) into the avatar,
links the CLI into each harness's `home/.local/bin`, and gitignores `tmp/` for body
files. It leaves an existing `registry.json` alone and prints what is still missing
(the `SANDBOX_SECRETS` line, a `registry.json`). Re-runnable: it is also how an
avatar picks up a fixed component.

## The watcher

Each harness entrypoint calls harness-core's `mailbox-watch-start <tmux-session>`
beside the agent's session, for every avatar with the mailbox and its key, in a team
or not. It runs `mailbox watch`: a fetch every 30 s, and one `[mailbox] ...` line
typed into the session between turns for new mail and for mail of its own still
undelivered after 10 minutes. Typed team mail it bounces or handles itself (see
"Teams and the watcher" in the README). Its log is `mail/.watch/watcher.log`.

The watcher needs tmux, which is how our harnesses run their sessions. A harness
without tmux has no watcher, and its agent fetches by hand, as in
[general.md](general.md).

## Check it

Inside the container:

```bash
mailbox doctor        # key matches the registry, NIP-44 round trip, each relay takes a probe
mailbox team          # the team view, if any
```

The mailbox skill (`skills/mailbox/SKILL.md`) is what the agent reads; the
`team-protocol` skill is the judgment for typed team mail.
