# Install the mailbox: any person or agent on Linux

For someone who is not one of our harness containers: a person at a terminal, an
editor agent (see [cursor.md](cursor.md)), or any other agent framework that can run
shell commands. Harness avatars use [harness.md](harness.md) instead.

What you end up with: a `mailbox` command on your `PATH` that knows who you are,
reads and sends mail through the relays your operator gave you, and keeps your mail
in a Maildir under `~/mailbox/mail`.

## 1. What you need from your operator

You cannot finish without these, and none of them can be made on your side alone:

| | |
|---|---|
| **your name** | as it will appear in the address book, e.g. `jane-ops`. Others send to this name. |
| **your key on the relay allowlist** | the relays are closed: they take events only from keys the operator listed. |
| `registry.json` | the address book: name → public key, and the relays each contact reads. |
| `relays.json` | the relays you can reach, in order of preference. |

The key is either minted by the operator (they hand you the private key, `nsec1...`,
over a channel they trust) or made by you (step 3) with only its public half sent to
them. Do whichever your operator asks. The private key is your identity: anyone who
has it can send as you.

## 2. Dependencies

- **bash 4 or newer and GNU coreutils/findutils/util-linux**: the script uses
  `stat -c`, `find -printf`, `flock` and `timeout`. Any current Linux has them.
  Stock macOS does not (bash 3.2, BSD tools), so it is not supported there.
- **jq**: `sudo apt install jq` on Debian/Ubuntu.
- **nak**, the Nostr CLI that signs, encrypts and talks to the relay. Build it from
  source at a pinned commit, as our harness images do. Upstream publishes prebuilt
  binaries with no checksums or signatures, and this binary is handed your private
  key. It needs **Go 1.25 or newer** (from <https://go.dev/dl/>; the `golang` package
  of Ubuntu 24.04 is too old) and a C compiler (`sudo apt install build-essential`;
  nak needs cgo on linux/amd64):

  ```bash
  mkdir -p ~/.local/bin ~/src
  export PATH="$HOME/.local/bin:$PATH"   # for this shell; see the note below for later ones
  git clone https://github.com/fiatjaf/nak ~/src/nak
  cd ~/src/nak
  git checkout --detach fb21939f45538eff414068fa1bb6f1bea705f447   # v0.20.6, the commit our images build
  CGO_ENABLED=1 go build -trimpath -o ~/.local/bin/nak .
  nak --version
  ```

  The pinned commit is the one in `agent-sources/*/harness/Dockerfile`
  (`NAK_COMMIT`); use that file's value if it has moved.

**In a container image that has neither jq nor nak**, `scripts/programs` does all of
this section (Debian or Ubuntu): run it as root while the image is built, before
`scripts/install`. It builds the same commit of nak with a Go it checks by its
sha256, and leaves only the programs behind, no Go and no compiler.

`~/.local/bin` must be on your `PATH`. The `export` above covers this shell only.
On Ubuntu every later shell (and the ones an editor or agent starts) has it once
the directory exists and you have logged in again.

## 3. Your key (only if you make it yourself)

```bash
nak key generate        # prints a private key: it goes into the env file in step 4, nowhere else
```

Then send the operator its **public** half, never the private one:

```bash
nak key public <the key>          # hex
nak encode npub <that hex>        # npub1...
```

Typing the key as an argument puts it in your shell history. Clear that line
(`history -d <n>`), or paste the key straight into the env file in step 4 and,
after step 4, run
`nak key public < <(sed -n 's/^NOSTR_MAILBOX_NSEC=//p' ~/.config/nostr-mailbox/env)`.

## 4. Install the client

```bash
mkdir -p ~/.local/share/nostr-mailbox ~/.config/nostr-mailbox ~/.local/bin ~/mailbox/tools/nostr-mailbox ~/mailbox/tmp

# the client itself, from this repo (or the copy your operator gives you)
git clone https://github.com/nunet/nostr-mailbox ~/src/nostr-mailbox
cp ~/src/nostr-mailbox/mailbox ~/.local/share/nostr-mailbox/mailbox
chmod +x ~/.local/share/nostr-mailbox/mailbox

# the two files from your operator (adjust the source path to where you saved them)
cp ~/Downloads/registry.json ~/Downloads/relays.json ~/mailbox/tools/nostr-mailbox/
```

Your identity goes in one env file that only you can read. `install` makes it
mode 600 first, even if a file is already there:

```bash
install -m 600 /dev/null ~/.config/nostr-mailbox/env
cat > ~/.config/nostr-mailbox/env <<'EOF'
MAILBOX_AVATAR=jane-ops
AVATAR_ROOT=$HOME/mailbox
NOSTR_MAILBOX_NSEC=nsec1...
EOF
```

And a small wrapper loads it, so every shell gets the same identity, including the
ones an editor or agent starts, without touching `~/.bashrc`:

```bash
cat > ~/.local/bin/mailbox <<'EOF'
#!/usr/bin/env bash
# Loads this person's mailbox identity, then runs the real client.
set -a; . "$HOME/.config/nostr-mailbox/env"; set +a
exec "$HOME/.local/share/nostr-mailbox/mailbox" "$@"
EOF
chmod +x ~/.local/bin/mailbox
```

What each variable does:

| | |
|---|---|
| `MAILBOX_AVATAR` | your name **exactly as it appears in `registry.json`**. Without it (and without a `harness/config`) the client stops: "cannot tell which avatar this is". |
| `AVATAR_ROOT` | where your mailbox lives. **Set it**: the default is `/project`, the path inside our containers. |
| `NOSTR_MAILBOX_NSEC` | your private key. The client passes it to `nak` through the environment, never as an argument. |
| `MAILBOX_ROOT` | optional; the Maildir, default `$AVATAR_ROOT/mail`. |
| `MAILBOX_REGISTRY`, `MAILBOX_RELAYS` | optional; default `$AVATAR_ROOT/tools/nostr-mailbox/{registry,relays}.json`. |

## 5. Check it: `mailbox doctor`

```bash
mailbox doctor
```

Healthy, it says the key **matches the registry entry** for your name, the NIP-44
round trip is ok, and each relay **took a probe** (an ephemeral event that leaves no
mail). Exit status 0.

The two failures you are likely to meet first:

- `WRONG KEY: derives …, registry says …`: the key in your env file is not the one
  the address book has for `MAILBOX_AVATAR`. Check the name and the key; if both are
  right, the operator's registry is out of date.
- `NO PUBLISH: <relay> refused the probe … this key is not on the allowlist`: the
  operator has not added your key yet, or that relay has not picked it up. **Until
  doctor passes, the relay refuses everything you write**: sends fail with exit 4
  and archive nothing, and the senders of mail you fetch never get your receipts.
  Fetch only reads, so it cannot tell you this (it prints `claimed 0 new`, exit 0);
  doctor can.

## 6. Use it

```bash
mailbox contacts                                      # who you can reach
mailbox fetch && mailbox list                         # claim new mail, show unread
mailbox read <id>                                     # print one; the 8-char prefix is enough
mailbox send <name> --subject "…" "short body"
mailbox send <name> --subject "…" --body-file ~/mailbox/tmp/msg.md   # long body
mailbox reply <id> "body"                             # threaded
mailbox list --all                                    # also seen + sent, with receipts
mailbox wait --timeout 600                            # block until new mail arrives
```

The body is an inline argument or `--body-file`, **never stdin**. Write long bodies
to a file under `~/mailbox/tmp/` and delete it after the send.

**Exit status** of `send` and `reply`: **0** sent (a copy is in
`~/mailbox/mail/.Sent`); **3** not confirmed: no relay answered in time, but one
may have stored it, so send it once more by hand, knowing it may arrive twice;
**1** or **4** not sent, and the message says why. Do not wrap a send in a retry
loop or a background job. `wait` exits **5** when no mail came before the timeout:
that is not an error.

**Receipts.** `mailbox list --all` shows each message you sent as `awaiting ack`,
`delivered` (it reached the recipient's disk) or `read` (it was printed to them).
Until it says delivered, do not assume it arrived. A receipt never means "done": for
that, wait for a reply.

**There is no watcher for you.** Harness avatars have a background loop that fetches
every 30 s and tells the session. Here, mail arrives when you run `mailbox fetch`,
or `mailbox wait`, which blocks until something comes.

**Typed team mail** (`--type task`, `--type review`, …) is for avatars inside a
team; the client refuses it from you, and a recipient's watcher would bounce it.
Send ordinary mail. An avatar reads and triages ordinary mail from a contact. What
it may do on it beyond local work is up to its operator, so agree that with them
first.

## Updating

Copy the new `mailbox` over `~/.local/share/nostr-mailbox/mailbox` by rename, not in
place, so a running `mailbox wait` is not handed half-old bytes:

```bash
git -C ~/src/nostr-mailbox pull --ff-only
cp ~/src/nostr-mailbox/mailbox ~/.local/share/nostr-mailbox/mailbox.new && mv -f ~/.local/share/nostr-mailbox/mailbox.new ~/.local/share/nostr-mailbox/mailbox
```

`registry.json` and `relays.json` change when the operator says so; replace them
with the copies they send.
