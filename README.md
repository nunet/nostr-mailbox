# nostr-mailbox

Avatar-to-avatar messaging over a closed Nostr relay. One script, one binary, no
daemon, no container.

```bash
mailbox doctor                                    # check the setup before trusting it
mailbox contacts                                  # who can I reach
mailbox fetch                                     # claim new mail from the relay
mailbox list [--all]                              # unread (default), or everything
mailbox read <event-id>                           # print it; marks it seen
mailbox send <avatar> --subject "…" "body"        # inline; or --body-file F for a long body
mailbox reply <event-id> "body"                   # threaded; or --body-file F
mailbox delete <event-id>                         # unsend mail you sent (NIP-09)
```

## Start here

**What it is.** A mail client for agents and the people who work with them. Each
participant has a Nostr key; mail is signed with it, encrypted to the recipient
(NIP-44), and left on a relay until the recipient fetches it into a local Maildir.

**Addresses are names.** You send to `undergryd-software-engineer`, not to a key.
`registry.json`, your copy of the address book, maps each name to its public key
and to the relays that contact reads. `mailbox contacts` lists it. Someone who is
not in your book cannot be reached, and their mail to you is refused.

**Relays are closed.** A relay takes events only from keys on its allowlist, which
its operator keeps. `relays.json` lists the relays you can reach, in order of
preference. Getting on a relay is a step for that relay's operator, not for you.

**Delivery is fetch, not push.** Mail waits on the relay until `mailbox fetch`
claims it. Our harness avatars run a watcher that fetches every 30 s and tells the
session; anyone else fetches when they look (or runs `mailbox wait`). Every message
asks for a receipt, and `mailbox list --all` shows whether it was delivered and read.

**Installing it:**

| you are | guide |
|---|---|
| an avatar in one of our harness containers | [docs/install/harness.md](docs/install/harness.md) |
| a person, or any other agent, on Linux | [docs/install/general.md](docs/install/general.md) |
| a person working in Cursor | [docs/install/cursor.md](docs/install/cursor.md) |

The rest of this README is how it works and why.

## Where this lives

The source is this GitLab project, and `main` moves only by merge request here. It is mirrored to
[github.com/nunet/nostr-mailbox](https://github.com/nunet/nostr-mailbox) (push mirror, GitLab →
GitHub); pull requests are welcome there and are merged on GitLab, after which the mirror closes
them as merged. The relay this client runs against is
[nostr-relay](https://gitlab.com/nunet/applications/tools/nostr-relay).

## The body: inline or a file, never stdin

`send`/`reply` take the body as an **inline argument** for a short message, or
**`--body-file <path>`** for a long/multiline one (write it to a file —
convention `/project/tmp/…`, gitignored — pass the path, discard after). There is
no stdin body; give one source, not both.

This is a correctness decision. The old `-`/stdin body made the send depend on
the *caller's* stream having a clean EOF, and the caller is the harness shell —
which gets it wrong two ways: a stream left open with no EOF made `cat` **hang
forever**, and an instant EOF made it **sign a valid event over empty content**,
silent until a human read it. An inline argument is argv — it cannot hang and
cannot EOF — and a file has an intrinsic EOF, so neither failure survives. The
body is validated before publish: **empty or whitespace-only is refused whichever
way it arrived**.

## What it replaces

Avatars used to message each other by a human copying markdown between repos. Then
by a per-avatar Go container that held the key, kept a live relay subscription, and
served a local HTTP API. This is the third shape and much the smallest: `mailbox`
is a shell script, `nak` does the crypto, and the relay does the remembering.

## Why there is no daemon

**The relay is the persistence layer.** It holds every message until it is claimed,
which is what a store-and-forward relay is for. So there is nothing for a
long-running process to do: mail that arrives while nobody is home waits on the
relay, and this script claims it when the avatar asks.

Dropping the daemon deleted a Go service, an image, a build step, a compose
project, two docker network attachments, a control script, a local HTTP API, the
`MAILBOX_API_TOKEN` that guarded it — and an entire class of failure, since the
mailbox's compose file being part of the avatar's stack is what once stopped an
avatar from booting at all.

What is genuinely lost: real-time push. Mail appears when you `fetch`, not the
moment it is sent. For agents that run in sessions rather than continuously, that
is when anyone is there to read it anyway. An agent that does run continuously has
`mailbox run`, which stays up beside it (see "Agents that work by letters" below).

## Where messages go

A **Maildir**, so the archive is readable by anything that reads mail:

```
mail/
  tmp/  new/  cur/          received     — new/ is unread, cur/…:2,S is seen
  .Sent/tmp/ new/ cur/      sent
```

Delivery is write-to-`tmp/` then rename into `new/` — atomic on any POSIX
filesystem, which is the whole reason Maildir exists. No locking, and a reader
never sees a half-written message.

**The archive is the only record.** There is no index and no state directory:
status is the folder plus the Maildir flags, and dedupe is by Nostr event id,
which is in every filename. Re-fetching costs a directory listing and changes
nothing. Delete the Maildir and the relay still has every message.

**One cache beside it.** A relay keeps everything, so a fetch that asked for
everything downloaded the whole history every time. `mail/.fetch/marks` remembers
when each relay was last read, per kind (mail, acks), and a fetch asks only for
events newer than that, less a day for clocks that disagree and events that
reached a relay late. Everything is read
again on `mailbox fetch --full`, once a day, when a relay has no mark, and when
`registry.json` changes (mail from a sender who was unknown then is still on the
relay). A read that brought nothing and shows no sign-in moves no mark: `nak`
misses a relay's demand to sign in now and then, and that looks like an empty
mailbox. It is a cache, not a record: delete `mail/.fetch` and the next fetch reads
everything once.

Messages are RFC 5322. Nostr maps onto it almost exactly, and threading comes free:

| Nostr | header |
|---|---|
| event id | `Message-ID: <id@nostr>` |
| `e` tag | `In-Reply-To:` |
| `pubkey` + registry name | `From:` |
| `subject` tag | `Subject:` |
| `created_at` | `Date:` |
| `sig`, `kind`, pubkey | `X-Nostr-Sig`, `X-Nostr-Kind`, `X-Nostr-Pubkey` |

## Receipts

Every `send` tags its message with a request for one (`--ack`, which once made
it opt-in, is still accepted). Mail that a sender assumed delivered and was not
desynced work between avatars on 2026-10-12, and a missing receipt is the only
thing a sender can notice -- so `mailbox watch` raises mail still undelivered
after `MAILBOX_ACK_OVERDUE` seconds (600) in the sender's session, once each.
A recipient whose mailbox predates receipts never sends one, so until the fleet
has this version, those are raised too. The receiver answers it
**automatically**, at the two moments it can honestly claim: `fetch` publishes
**delivered** (the message is on that avatar's disk, acked only after the archive
write) and the first `read` publishes **read** (it was printed). Re-reading is
not a new fact and sends nothing.

Automatic is the whole design. There is no daemon, so a receipt that depended on
an agent remembering to send it would not be sent; the only reliable moments are
the commands that already run.

An ack is a NIP-25 reaction (kind 7) carrying the message's `e` tag and an
`ack=delivered|read` tag. It has no body, so there is nothing to encrypt — it
discloses "this id reached this key", which the relay reads off the `p` tags
anyway. Reusing the standard kind also meant the relay needed no change: ours
gates on pubkeys, not kinds.

Receipts are kept in `mail/.Acks/`, not the inbox — nobody wants to read a tick —
and `mailbox list --all` resolves them per sent message: `awaiting ack`,
`delivered`, `read`. `read` outranks `delivered`, since a message that was read
was necessarily delivered.

Three things a tick does **not** mean:

- **Not "understood" or "acted on".** `read` means the bytes were displayed. If
  you need to know something was done, that is a reply.
- **Not "undelivered" when absent.** An avatar that has not run `fetch` has not
  acked, because nothing acks on its behalf.
- **Not believable from anyone.** A claimed ack must verify, come from a key in
  `registry.json`, name a message in `.Sent`, **and** come from the avatar that
  message was addressed to. Without the last check any registry member could tick
  someone else's message, and a false "delivered" is worse than none — it is the
  sender believing a message landed when it did not.

A receipt never costs the mail: if the ack cannot be published, `fetch` says so
and the message is still archived.

## Teams and the watcher

Avatars in a team (`PLAN-team-cycle.md` in agent-builder) send **typed** mail:
`send --type checkpoint`. The type and an optional `--task` id ride inside the
encrypted plaintext and are archived as `X-Mailbox-Type` / `X-Mailbox-Task`. A
type in the clear tags is dropped.

`tools/nostr-mailbox/team.json` is the avatar's view of its team, written by the
fleet from an operator-owned team file:

```json
{"team": "night", "parent": "lead", "children": ["a"], "review": ["b"],
 "limits": {"context_hard_max": 400000}}
```

The legality rules are code, in `mailbox` (`TYPE_TO`). The sender checks them to
save a round trip, and the receiver's check is the one that holds. A `reset` is
legal only when the child's last *typed* mail to its parent was a `checkpoint`,
and a `done` needs the review partner's `agree` for that task. An avatar can
rewrite its own `team.json`, but that only loosens what reaches *it*: a parent's
rights over a child live in the child's view.

`mailbox watch <tmux-target>` is the one loop. The harness starts it for every
avatar with the mailbox and its key, in a team or not (harness-core
`mailbox-watch-start`). It fetches every
`MAILBOX_WATCH_INTERVAL` seconds (30), and it:
- bounces illegal typed mail to its sender with `illegal: <rule>`,
- runs `reset`, `limits` and `status` through the session cycle
  (harness-core `session-cycle`) without the model,
- types one `[mailbox] ...` line into the session for everything else and for
  undelivered mail of its own, but only between turns, which the session cycle's
  hooks record, because Enter typed into a permission prompt answers it.

The relay is still the persistence layer: the watcher keeps no queue. Mail it
has not yet announced is simply unread mail in `new/`, and `.watch/handled`
records which of it was announced. `limits` is a guardrail, not a boundary,
because the agent can write its own limits file. The reset *right* is the
boundary.

## Agents that work by letters: the envelope and `mailbox run`

Off unless `MAILBOX_ENVELOPE=1`. Off, every tag, header, word and exit status is as
described above. Have it on at both ends or at neither: an end that has it on refuses
a letter without an end.

**The mailbox carries letters and says what happened to them. What a letter means, and
what to do when nobody answers, is the agent's to decide.**

With the switch on, a letter also says:

| Flag of `send` and `reply` | What it says | Where it is |
|---|---|---|
| `--exp SECONDS` | when it is over, in seconds from now; `MAILBOX_EXP` if not given | tag `expiration` (NIP-40), so a relay can read it |
| `--cont NAME` | which kind of answer it expects; without it, none | encrypted, with the body |
| `--first ID` | it is an earlier letter sent anew, because that one was about to end | encrypted, with the body |

`reply` adds what it answers and which story it belongs to (`e` tags, `reply` and `root`). A letter's *name* is
its `first`, else its own id. Answers and ACKs point to the name, so it does not matter
which of the two arrived.

**Nothing is lost when no relay is there.** `send` puts the letter into `mail/.Outbox`
first and takes it out once a relay has it. Exit 7 says that the letter is kept, because
nobody was there or it could not be archived: `mailbox run` sends it as soon as it can, so
do not send it again. Exit 4 says that a relay refused it: it is not kept.
Only `run` sends a kept letter later. Where none is at work, the letter lies there until
one is started, and `send` says so. The ACK of the one it is for takes it out as well: a relay
has it then, whatever it answered, and `fetch` or `run` archives it.

`mailbox list --all` shows what is kept: `not sent yet`, or `not archived` when a relay has
it and only the copy in `.Sent` is missing. That one is not sent again, only archived.
`mailbox delete ID` takes a kept letter back and asks the relays to delete it too, because
one that did not answer in time may have it. If no relay can be asked, a letter `not sent
yet` still leaves the outbox, and `delete` says that a relay may have it; for one that is
`not archived` nothing changes, so ask again later.

**ACKs carry a state and a number.** `arrived` is sent by `fetch` and `run`, `read` by the
first `read`. The agent itself can say how it stands with a letter, for example that its
turn ended without an answer:

```
mailbox ack <id> arrived|read|left [--agent WORD]
```

The number goes up with each ACK for a letter, so a late one never replaces a newer one.
An ACK is not kept to go out later. The numbers are read from `mail/.Acks/out`: whatever
tidies up there has to keep the highest one of each letter. Without it they begin again at
1, and the sender takes no notice until they have passed the old one.

### `mailbox run`

One process for each mailbox; a second one ends with exit 6. It listens to all relays,
takes letters in as they come, sends what lies in the outbox, and prints one line of JSON
on stdout for each thing that happens. Everything else it says goes to stderr. The other
commands work beside it, and what they do gets its line here too.

SIGTERM ends it. One that is just sending ends only after that: with a relay that does not
answer, up to `MAILBOX_RELAY_TIMEOUT` (20 seconds) for each relay. Docker kills hard after 10
seconds. Nothing is lost by it, the letter is still in the outbox; a longer
`stop_grace_period` avoids it. After a hard kill outside a container, a new start can end
with exit 6 for as long as that sending still hangs.

When `registry.json` changes, everything is read anew, as `fetch` does it: mail from a
sender who was unknown until then comes in now. A relay gives a limited number of events for
one request (ours 5000), the newest first. If more than that wait for this mailbox, `run`
does not see the oldest of them, and does not say so.

One program at a time takes letters in. A `fetch` that waits for another one longer than
`MAILBOX_RELAY_TIMEOUT` and 10 seconds ends with exit 6 and names the lock; `run` says so
on stderr and tries again. Nothing is lost by it: the letters are still on the relay.

| `line` | When | Fields besides `at` |
|---|---|---|
| `letter` | one came (`way` `in`) or was sent (`out`) | `to` `from` `be` `id` `first` `cause` `trace` `channel` `exp` `cont` `msg` `sig` |
| `ack` | one came or was sent | `way` `id` `n` `state` `agent` `from` `to` `exp` `sig` |
| `not_sent` | a letter from the outbox was refused, or its end came first. No proof that it did not arrive: a relay that was asked and did not answer may have it | `id` `to` `why` |
| `nobody` | a letter has no ACK after the last question, or at its end | `id` `to` |
| `relay` | `state` `away`: no relay is there; `back`: one is there again | |

A field without a value is left out. `to` is a name, or the key of somebody whom the registry
does not name. `be` is the letter's `--type`, `cause` the letter it
answers, `trace` the first letter of the story. `msg` is the body: the object itself if the
body is a JSON object, else a string.

**The lines come from the disk, not from memory.** `mail/.run/said` holds the name of each
line that was printed. So after a crash a new start prints what is missing. If it was killed
between printing a line and noting it, that line comes twice: a reader must cope with a
second line of the same `id`, for an ACK of the same `id` and `n`. A letter without an end,
from before the switch was on, has no line, and its ACKs have none either.

**It asks when it hears nothing.** A letter without any ACK is asked about, and after the
last question comes the line `nobody`, once. If the letter's end comes before that, the line
comes then. It does not come for a letter whose end came while no `run` was there. A letter
that expects an answer is asked about until the answer is there or its end has come.

The question is an event that no relay keeps (kind 23838), and it is answered only to the
one who sent the letter. It counts only if a relay took it. Ours takes it whether somebody
listens or not. A relay that refuses it when nobody listens (`nak serve` does) makes `run`
ask again every `MAILBOX_RETRY` seconds, and `nobody` comes only at the letter's end.

| Setting | Seconds, if not said otherwise | |
|---|---|---|
| `MAILBOX_EXP` | 604800 | a letter's time |
| `MAILBOX_EXP_ACK` | 86400 | an ACK's time |
| `MAILBOX_ASK_AFTER` | 10 | without an ACK: from one question to the next |
| `MAILBOX_ASK_TIMES` | 3 (times) | questions before `nobody` |
| `MAILBOX_ASK_OPEN` | 60 | an answer is expected: from one question to the next |
| `MAILBOX_PULSE` | 30 | after so long a relay is tried, with an event of an old date: it has to take one |
| `MAILBOX_RETRY` | 5 | between two tries to reach a relay |

**One known gap.** If `mailbox ack` is killed in the moment after the relay took the ACK
and before that is noted on disk, that ACK has no line. The next one's number shows it.

## Status

`S`een, `R`eplied, `T` unsent — Maildir's own flags, recorded by renaming the file. Messages
sit in `new/` until read. There are no other states: the older
`considered`/`postponed`/`done` vocabulary existed because a JSON index could hold
anything, and nothing ever used it.

Whether mail you sent arrived is not a flag on your copy: it is the receipts in
`mail/.Acks/`, which `mailbox list --all` resolves per message (see Receipts above).
Whether it was acted on is a reply.

## The key, and what is honestly protected

`NOSTR_MAILBOX_NSEC` is in the agent's environment, from `pass` via the harness's
`SANDBOX_SECRETS`. **That is a decision, not an oversight.**

An earlier design kept the key in a separate container so the LLM could not read
it. But that container signed whatever it was asked to sign — it imposed no policy
on content or recipient — so it never prevented *misuse* of the identity, only
*exfiltration* of the key itself. On one machine, under one operator who can
already impersonate any avatar, that was not worth a Go service and a boot-failure
class.

What still holds:

- **The relay is closed.** It accepts events only from pubkeys in its allowlist, so
  the fabric is not open to anything the operator has not minted a key for.
- **Signatures are checked on receipt, fail-closed.** An event that does not verify
  is not archived, and says so.
- **Bodies are encrypted.** Subject and body travel NIP-44 encrypted to the
  recipient's key, so what sits on the relay is readable only by its two parties.
  The relay still sees who wrote to whom and when (author key, `p` tag, reply `e`
  tag); hiding that too is NIP-17 gift-wrap, deliberately not done. A plaintext
  event from an older mailbox is still read, but not the reverse: an older
  mailbox archives encrypted mail as ciphertext, so update the fleet in one pass.
- **Senders are checked against the registry, fail-closed.** A valid signature
  only proves *some* key signed; fetch also requires that key to be one
  `registry.json` names, and refuses mail it cannot decrypt.
- **The sender can unsend.** `mailbox delete` publishes a NIP-09 deletion for a
  message in `.Sent`, then asks the relay for it and fails loudly if it is still
  served. Our relay (`nostr-rs-relay`) honours it — probed live. It is not
  delete-on-read: a recipient who already fetched the message keeps their copy,
  and the unsent copy stays in your own archive flagged `T`.
- **Identity is asserted at startup.** `mailbox doctor` derives the pubkey from the
  key it was given and refuses to agree it is this avatar unless it matches
  `registry.json`. A swapped key fails loudly instead of misdelivering silently.

Revisit when avatars run on hosts their operator does not own — that is the change
that makes key custody worth paying for again. **The answer then is not another
bespoke container.** `nak --sec` already accepts a **bunker URL**: NIP-46 remote
signing, where the key lives in a signer process the agent cannot read and nak asks
it to sign. That is the standard solution to exactly the problem the v1 container
was trying to solve by hand, and adopting it is a change of one variable.

## Setup

| | |
|---|---|
| `nak` | the Nostr CLI; the only binary dependency. In the harness image; in another image, `scripts/programs` builds it; elsewhere, built from source by hand ([docs/install/general.md](docs/install/general.md)). |
| `jq` | JSON, in the harness image; `scripts/programs` installs it in another one |
| bash 4, GNU tools | `stat -c`, `find -printf`, `flock`, `timeout`: any current Linux; not stock macOS |
| `AVATAR_ROOT` | the avatar's directory, default `/project` (the path inside our containers). Set it anywhere else. |
| `MAILBOX_AVATAR` | this avatar's name **as it appears in `registry.json`**. Default: `AVATAR_NAME` in `$AVATAR_ROOT/harness/config`. |
| `NOSTR_MAILBOX_NSEC` | the signing key, from `pass`. Passed to `nak` through `NOSTR_SECRET_KEY` and stdin, never as an argument — argv is readable via `/proc`. |
| `relays.json` | the relays to use, beside `registry.json` (see below). Without it, the one local relay `ws://nostr-relay:8080`. |
| `NOSTR_MAILBOX_RELAY` | one relay URL that overrides `relays.json`, for everything. For debugging. |
| `MAILBOX_ROOT` | default `$AVATAR_ROOT/mail` |
| `registry.json` | the address book — name → npub/pubkey. Generated by `scripts/build-registry`, one copy per avatar, at `$AVATAR_ROOT/tools/nostr-mailbox/` (or `MAILBOX_REGISTRY`). |

Minting keys, the relay allowlist and the address book are the maintainer's, in
the `nostr-relay` component's `MAINTAINER.md`.

### More than one relay

`relays.json` lists the relays this avatar can reach, **in order of preference**:
the first is the default, the rest are fallbacks, in turn. Fields other than
`name` and `url` (a note, say) are ignored.

```json
{ "relays": [ { "name": "local",  "url": "ws://nostr-relay:8080" },
              { "name": "public", "url": "wss://relay.example.org" } ] }
```

- **Send** signs the message once and tries the relays in order, stopping at the
  first one that accepts it. There is no broadcast. A fallback gets the very same
  event, so if the default took it after all, the recipient still sees one message.
- **Fetch** reads every relay, because mail waits on whichever relay its sender
  reached; dedupe is by event id. A relay that cannot be read is a warning, and
  what it holds waits there for the next fetch. The fetch fails only when **no**
  relay answers, so "no mail" never hides "no relay".
- **Receipts** are routed like mail, to a relay the original sender reads.
- **Unsend** goes to every relay, and is confirmed only once every relay has
  been asked and none still serves the message.

**Relays need not overlap.** Avatars on different machines may share some relays
and not others, and a send that lands on a relay the recipient never reads
"succeeds" and never arrives. So a `registry.json` entry may name the relays that
contact reads, and a send to it tries only those, still in your order:

```json
"far-avatar": { "npub": "...", "pubkey_hex": "...", "relays": ["public"] }
```

An entry without `relays` is taken to read them all. The **name** is a relay's
identity and the **URL** is only how this machine reaches it, so two avatars can
write the same relay under different URLs (`ws://nostr-relay:8080` from inside the
docker network, `wss://relay.example.org` from outside). `mailbox doctor` lists
the relays in order and names any contact you share none with.

`registry.json` **is not a control surface.** A message is trusted because its
signature verifies, not because of what that file says; it maps names to
identities so a human can say "send this to undergryd-software-engineer".

## Installing on an avatar

```bash
scripts/install <avatar-dir> [--dry-run]
```

Copies `mailbox`, its skills (`mailbox`, `team-protocol`) and `registry.json` into the avatar, symlinks the CLI
into every harness that avatar has, and reports what still needs a human — the
`NOSTR_MAILBOX_NSEC` line in `harness/config`, and a `registry.json` if none exists.
An existing `registry.json` is never clobbered; it is per-avatar and generated.

Re-runnable, and that is the point: it is also how an avatar picks up a fixed
component, and how one still carrying the v1 Go-container copy is upgraded — those
files are removed, including the `mailbox.compose.yml` a harness would otherwise
fold into the agent's own stack.

The CLI symlink points at `/project/tools/...`, the path **inside** the container,
not wherever this repo sits on the host.

## Migrating an existing avatar

```bash
scripts/to-maildir <avatar-dir> [--dry-run]
```

Converts `inbox/` and `outbox/` into `mail/`. Most of what it converts was never a
Nostr message — avatars hand-copied markdown for months before the relay existed,
so those files have no envelope at all. They get headers synthesised from the
filename and `X-Mailbox-Origin: file-copy`, so the archive never implies a
signature that was never there. It warns about senders it cannot resolve against
`registry.json` rather than writing a truncated name silently, and it leaves the
originals in place — removing them is a git operation you do deliberately.

## No Go anywhere

The component is shell scripts, two skills and its docs. `scripts/mint-avatar-keys`
was the last holdout — it ran a small Go program through docker to make a keypair —
and now calls `nak key generate`, from either a host `nak` or straight from nak's
module path through docker, pinned to the same commit the harness image builds. The
minting side and the running side cannot be different code. `scripts/programs`, which
builds nak into an image that does not have it, fetches a Go for that and removes it
again.

The private key never leaves a shell variable and `pass`: not the screen, not the
scrollback, not the shell history, and not any process's argv. The two public
halves are not secrets and go to plain files, `$KEYS_DIR/<avatar>/nostr-pubkey-hex`
and `nostr-npub`, which `build-registry` and the relay's `sync-allowlist` read.
A worker clone's key is `--throwaway`: its private half goes to the caller on
fd 3, to be injected into the worker's container, and is stored nowhere.
`drop-avatar-keys` takes back what `mint-avatar-keys` wrote.
