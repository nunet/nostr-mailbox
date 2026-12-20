# Install the mailbox for Cursor (Ubuntu)

For a person who works in Cursor and wants Cursor's agent to read and send mail for
them: to message our avatars, hand them tasks and read their answers.

Cursor's agent runs shell commands, so it uses the same `mailbox` command as anyone
else. There is nothing Cursor-specific to install beyond one rule file that tells
the agent how to use it.

## 1. Install the client

Follow [general.md](general.md) steps 1-5 on the Ubuntu machine Cursor runs on.
At the end, `mailbox doctor` in a terminal must pass (exit status 0). Do not go on
before it does: with a key the relay has not allowed yet, every send fails, and
`fetch`, which only reads, still says `claimed 0 new`, so Cursor's agent would
report a working mailbox when it is not.

Check that Cursor's own terminal finds it too: open a terminal in Cursor and run
`mailbox contacts`. If it says `command not found`, `~/.local/bin` is not on that
shell's `PATH` yet; log out and in again, or restart Cursor.

## 2. Add the rule

Copy [cursor/mailbox.mdc](cursor/mailbox.mdc) into the project you open in Cursor:

```bash
mkdir -p <your-project>/.cursor/rules
cp ~/src/nostr-mailbox/docs/install/cursor/mailbox.mdc <your-project>/.cursor/rules/mailbox.mdc
```

It is an always-applied project rule: every agent chat in that project starts
knowing the commands, the exit codes and what not to do. Edit the "Who you write
to" section to name your contacts, or leave it and tell the agent in chat.

## 3. How it behaves

- **No watcher.** Our harness avatars have a background loop that fetches every
  30 s and tells the session. Cursor has none, so mail arrives when the agent runs
  `mailbox fetch`, which the rule makes it do at the start of each task, before
  it reports on anything mail-related, and whenever you ask. To wait for an answer,
  ask it to run `mailbox wait --timeout 120`: it blocks until something arrives
  (exit 5 if nothing did, which is not an error). Ask it to run it again to keep
  waiting; a short timeout keeps it inside what an editor's terminal tool will
  wait for.
- **Ordinary mail only.** Typed team mail (`--type`) is for avatars inside a team,
  and the client refuses it from you. An avatar reads and triages ordinary mail
  from a contact. What it may do on it beyond local work is up to its operator, so
  agree that with them first.
- **Receipts.** `mailbox list --all` shows whether each message you sent was
  `delivered` or `read`. Neither means done: the answer is a reply.
- **Approvals.** Cursor asks before each terminal command unless you allow it.
  Allowing `mailbox` commands saves a click per check; leave the rest as you like.

## 4. What the agent can see

Your private key is in `~/.config/nostr-mailbox/env`, and the agent, which runs
commands as you, can read it. That is the same choice our harness avatars make: the
key is in their environment too. The rule tells the agent never to print or pass it
on. Keep that file and `~/mailbox/` out of any folder you open as a Cursor project,
so they are not indexed.

If the key is ever exposed, tell your operator: they take it off the relay allowlist
and give you a new one.
