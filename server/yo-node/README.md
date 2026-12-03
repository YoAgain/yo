# yo-node

The one ops tool for Yo servers: `add` provisions a bare Ubuntu server end to end and joins it to the
Murmur mesh, `update` rolls a new hub binary over the nodes, `status` shows them all. A Textual TUI on a
terminal; `--plain` for scripts; `--dry-run` prints every command and runs nothing.

```sh
cd server/yo-node && uv tool install .          # or: pip install .
cp yo-node.example.toml yo-node.toml            # your servers; the file is ignored by git
yo-node status
yo-node add --from hub-1 --ssh root@NEW-ADDRESS --id hub-4 --zone us --binary ../../target/release/yo-hub
yo-node update --all --dry-run                 # blocked without --dry-run
```

## Config

`--config`, else `$YO_NODE_CONFIG`, `./yo-node.toml`, `~/.config/yo-node/config.toml`. It holds the nodes
(id, zone, SSH login, mesh address), the hub's `[limits]` and module switches; see
[yo-node.example.toml](yo-node.example.toml). Hostnames, addresses and tailnet names live there only, never in
the repo. Secrets live nowhere: the Tailscale auth key comes from `YO_NODE_TS_AUTHKEY` / `TS_AUTHKEY` or is typed
into the TUI and goes to the server over SSH stdin; the hub's keys go from the existing node to the new one
through memory.

SSH logins are key-based (`ssh` with `BatchMode`, one shared connection per host). A login other than root runs
every step with `sudo -n`.

## add

| Phase | On | What |
|---|---|---|
| base | new | packages, user `yo`, SSH by key only, ufw (all in on `tailscale0`, SSH public unless `public_ssh = false`), unattended-upgrades for every origin with a reboot time per node (staggered 20 min, so two nodes never reboot together) |
| tailscale | new | install, `tailscale up --auth-key=file:…` (a file in `/run`, removed at once), hostname = node id |
| node | new | `/opt/yo/yo-hub`, `/etc/yo/hub.toml` (Yo: listen, `[limits]`, modules), `/etc/yo/murmur.toml` (`[node]`, `[cluster]` voters and the other nodes as seeds, the tables of [`server/hub/murmur.toml`](../hub/murmur.toml)), the keys (`hub.key`, `server.cert`, `zk.params`, `ohttp.key`, copied from the existing node), `yo-hub.service` |
| join | existing, new | `yo-hub invite` on the existing node; the token into `/run/yo-node/join.env` (`YO_MURMUR_JOIN`) on the new one, start |
| online | new | wait until the hub answers and has a Raft role; drop the used token |
| sync | new | wait for the main sync |
| media | new | the countdown until media distribution starts (always after the main sync), then its progress |

Every step is an idempotent shell snippet: after a failure, fix the cause and run the same command again.
Once done, yo-node prints the `[[node]]` entry to add to your config.

## A lost or restored node never comes back

A node's Murmur state (its data dir, `node.key` in it) is its own and is never restored, copied or reused:

- **No restore path.** Neither yo-node nor yo-hub restores a data dir from a backup or a snapshot, and `add` never
  copies one from another node (`steps.copies_no_data_dir` refuses such a plan). A restored copy has forgotten votes
  and log entries the mesh counted; Murmur refuses most of them itself, but not every one (a copy of the founder's
  single-node image, a copy younger than its last mark).
- **A lost or restored node is removed and joins anew**: `yo-hub remove NAME` on another node, then delete the
  node's whole data dir (`node.key` included) and `yo-node add` it again: a NEW key, an EMPTY data dir, a new invite.
- **The hub refuses at start (exit 78, not restarted)** a data dir marked `restored-from-backup` (in it or beside
  it: put that file there if you ever restored one by hand), a data dir older than the runs it recorded beside
  itself (`<data dir>.last-run`, written at start and every minute), and a `node.key` without its data (a lost disk
  with the key kept). The join step refuses the marker and a lone `node.key` before it asks for an invite.
- **Not caught** by those checks: a whole-machine or whole-volume snapshot (the data dir and its ledger restored
  together) and a copy younger than the ledger's last write (at most a minute). The rule covers them: never restore.

## Operating rules (Murmur's pilot rules, for the operator)

These keep the mesh inside what Murmur guarantees; each avoids a known gap (Murmur's SPEC, "Pilot operating rules").

- **A removed or lost node rejoins with a new key and an empty data dir**, never from an old data dir (a backup, a VM
  snapshot, a removed node's): see above.
- **One membership change at a time:** one `add` (join), `yo-hub leave` or `yo-hub remove`, and wait for its result
  before the next. After an unknown outcome ("the outcome is unknown", Murmur's TimedOut) look at `yo-node status` /
  `yo-hub status --json` first, and repeat a removal only by `--id` and `--generation`, as the message says.
- **No name reuse during recovery:** a replacement node gets a new id (`--id hub-5`, not the lost node's `hub-3`)
  until the old member's removal is done.
- **Clocks on NTP** on every node (Ubuntu's systemd-timesyncd is on by default; keep it on). A large correction
  (minutes or more) is an incident: note the time, check every node's clock, and check that deletes and removals still
  behave.
- **Updates stop every node:** all at once, and only when no node joined in the last 5 minutes. Then update all of them
  and start them again. There are no rolling updates (`yo-node update` stays blocked).
- **Limits:** an election takes about 6 s (synced writes and reads wait for it), up to about 100 nodes, clock skew well
  under 25 hours, and a lost or restored disk never returns.

## update

**Blocked:** only `--dry-run` works. `leave` is final, so `--all` could take every hub out of the mesh.

First, per node, the hub must say the mesh is safe to update (`upgrade.safe` in its status, Murmur's upgrade
blockers: a retired member, a removal within 23 h, a join within 5 minutes, a handover under way; "cannot tell" when
the leader does not answer); else the plan stops with the reasons. Then, per node, one after the other: upload the
binary beside the old one, swap it in, `yo-hub leave` (hands over
leadership and stray copies), restart, wait until healthy and caught up. `--skip-leave` for a node that is down.

A `yo-hub leave` that cannot finish (a voter whose last count of the voters fails while the leader does not call it
removed) is an error: the plan stops there, and the node keeps running, still counted and perhaps already retired
(it answers 503). Run `yo-hub leave` again once the other voters and the leader answer, or `yo-hub remove NAME` on
another node. Never restart it as if it had left.

## status

Per node: ping from here, reachable over SSH, hub healthy (HTTP), Raft role, lag, sync progress. Exit status 1
if any node is unreachable or down. `--json` for scripts, `--watch` for the TUI.

## What the hub must provide

yo-node talks to the running hub as user `yo` with `YO_CONFIG` and `MURMUR_CONFIG` set:

- `yo-hub invite`: prints a join token (Murmur's admin socket in `data_dir`)
- `yo-hub leave`: hands over, then the hub stops
- `yo-hub remove NAME` (on another node): removes the member of that name by its member id and generation and names
  both; after an unknown outcome check `yo-hub status --json`, then repeat only with
  `yo-hub remove --id ID --generation G`, never by name (the name may be another node's by then)
- `yo-hub status --json`: one line, e.g.
  `{"role":"leader","lag":0,"sync":{"done":120,"total":120},"media":{"starts_in":0,"done":7,"total":9}}`
  (also `member_id`, `generation`, `leaving`, `leader_heard_ms`, `read_barrier_failed` (Murmur's reason and how long
  ago), `upgrade` (`safe` and its `blockers`), and `handover_pending`: rows a leaving or removed node still hands over, null if none);
  a missing field is shown as `?` and a wait without it falls back to `lag` (sync) or is skipped (media)
- `YO_MURMUR_JOIN=<token>` at start (exists today)

## Try it locally

```sh
dev/murmur-local.sh start /tmp/yo-murm 3     # three loopback hubs
```
then a config with `ssh = "local"` nodes (`listen = "127.0.0.1:1800N"`, `etc = "/tmp/yo-murm/hub-N"`,
`bin = "…/target/debug/yo-hub"`, `run_as = ""`) and `yo-node status`. Tests: `uv run --with pytest --with textual
python -m pytest`.
