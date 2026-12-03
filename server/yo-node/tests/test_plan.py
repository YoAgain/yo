import json

import pytest

from yo_node import cli, config, run, steps

CFG = """
tailscale_tags = "tag:yo-node"
[[node]]
id = "hub-1"
zone = "eu"
ssh = "root@192.0.2.10"
[[node]]
id = "hub-2"
zone = "us"
ssh = "admin@192.0.2.20"
"""
SECRET = "tskey-auth-NEVER-PRINTED"


def write_config(tmp_path):
    path = tmp_path / "yo-node.toml"
    path.write_text(CFG)
    return str(path)


def dry(tmp_path, capsys, *args):
    assert cli.main(["--config", write_config(tmp_path), *args]) == 0
    return capsys.readouterr().out


def test_add_dry_run_prints_every_step_in_order(tmp_path, capsys, monkeypatch):
    monkeypatch.setenv("YO_NODE_TS_AUTHKEY", SECRET)
    out = dry(tmp_path, capsys, "add", "--from", "hub-1", "--ssh", "root@192.0.2.30", "--id", "hub-3",
              "--zone", "asia", "--dry-run")
    s = config.parse({"tailscale_tags": "tag:yo-node", "node": [
        {"id": "hub-1", "zone": "eu", "ssh": "root@192.0.2.10"},
        {"id": "hub-2", "zone": "us", "ssh": "admin@192.0.2.20"}]})
    n = cli.new_node(s, "root@192.0.2.30", "hub-3", "asia")
    plan = steps.add_plan(s, s.node("hub-1"), n, "yo-hub")
    headers = [line for line in out.splitlines() if line.startswith("# [")]
    assert len(headers) == len(plan)
    phases = [h.split("]")[0][3:] for h in headers]
    assert phases == sorted(phases, key=["base", "tailscale", "node", "join", "online", "sync", "media"].index)
    assert "apt-get install -yq curl ca-certificates ufw unattended-upgrades jq" in out
    assert 'Unattended-Upgrade::Automatic-Reboot-Time "03:40";' in out
    assert "ufw allow in on tailscale0" in out
    assert "--hostname=hub-3 --advertise-tags=tag:yo-node" in out
    assert "# stdin: tailscale-auth-key (secret from the operator, not shown)" in out
    assert SECRET not in out
    # invite on the existing node, the token into the new node's join.env, then online, sync, media
    assert "# [join] invite on hub-1 -- hub-1, ssh root@192.0.2.10" in out
    assert "runuser -u yo -- env YO_CONFIG=/etc/yo/hub.toml" in out and "/opt/yo/yo-hub invite" in out
    assert out.index("YO_MURMUR_JOIN") < out.index("# [online] bring online")
    assert out.index("# [sync] main sync") < out.index("# [media] media distribution")
    # keys go node to node, configs are shown in full
    assert "base64 -w0 /etc/yo/hub.key" in out and "# stdin: key:hub.key (from an earlier step" in out
    assert '#   seeds = ["hub-1:7400", "hub-2:7400"]' in out
    assert '#   id = "hub-3"' in out


def test_existing_non_root_node_uses_sudo(tmp_path, capsys):
    out = dry(tmp_path, capsys, "add", "--from", "hub-2", "--ssh", "root@192.0.2.30", "--id", "hub-3",
              "--zone", "asia", "--dry-run")
    assert "# [join] invite on hub-2 -- hub-2, ssh admin@192.0.2.20 (sudo)" in out
    assert run.argv(config.Node("hub-2", "us", "admin@192.0.2.20"), "true")[-1].startswith("sudo -n bash -c ")


def test_update_dry_run_is_rolling_with_leave(tmp_path, capsys):
    out = dry(tmp_path, capsys, "update", "--all", "--dry-run")
    titles = [line.split("] ", 1)[1].split(" -- ")[0] for line in out.splitlines() if line.startswith("# [")]
    one = ["safe to update (upgrade blockers)", "upload binary", "swap binary", "leave: hand over leadership and stray copies", "restart",
           "wait healthy", "catch up"]
    assert titles == one + one
    assert out.index("-- hub-1") < out.index("-- hub-2")
    assert "/opt/yo/yo-hub leave" in out
    out = dry(tmp_path, capsys, "update", "hub-2", "--skip-leave", "--dry-run")
    assert "leave" not in out and "-- hub-1" not in out


def test_no_secret_on_any_command_line():
    s = config.parse({"node": [{"id": "hub-1", "zone": "eu", "ssh": "root@192.0.2.10"}]})
    n = cli.new_node(s, "root@192.0.2.30", "hub-3", "asia")
    plan = steps.add_plan(s, s.nodes[0], n, "yo-hub")
    secret = [st for st in plan if st.stdin and st.stdin[0] in ("secret", "value")]
    assert {st.stdin[1] for st in secret} == {"tailscale-auth-key", "invite"} | {f"key:{k}" for k in config.KEYS}
    lines = []
    runner = run.Runner({"tailscale-auth-key": SECRET}, dry_run=True, out=lines.append)
    runner.run(plan)
    assert SECRET not in "\n".join(lines) and all("key:" not in st.script for st in plan)


def test_steps_run_locally_with_values_passed_through_stdin(tmp_path):
    n = config.Node("hub-1", "local", "local")
    out = tmp_path / "got"
    plan = [
        steps.Step("x", "produce", n, "echo token-123", capture="invite"),
        steps.Step("x", "consume", n, f"cat > {out}", stdin=("value", "invite")),
        steps.Step("x", "secret", n, f"cat >> {out}", stdin=("secret", "k")),
    ]
    run.Runner({"k": "-s3cret"}).run(plan)
    assert out.read_text() == "token-123-s3cret"


def test_failed_step_stops_the_plan(tmp_path):
    n = config.Node("hub-1", "local", "local")
    marker = tmp_path / "after"
    plan = [steps.Step("x", "fails", n, "echo boom >&2; exit 3"), steps.Step("x", "never", n, f"touch {marker}")]
    try:
        run.Runner().run(plan)
        raise AssertionError("expected Failed")
    except run.Failed as e:
        assert "exit 3" in str(e) and "boom" in str(e)
    assert not marker.exists()


class Seen:
    def __init__(self):
        self.events = []

    def progress(self, *a):
        self.events.append(("progress", *a))

    def countdown(self, s):
        self.events.append(("countdown", s))


def test_waits_read_the_status_contract():
    obs = Seen()
    st = lambda hub, healthy=True: {"reachable": True, "healthy": healthy, "status": hub}  # noqa: E731
    assert not run.done("online", st({}, healthy=False), obs)
    assert run.done("online", st({}), obs)  # a hub without status: healthy is enough
    assert not run.done("online", st({"role": "learner"}), obs)
    assert not run.done("sync", st({"sync": {"done": 3, "total": 10}}), obs)
    assert run.done("sync", st({"sync": {"done": 10, "total": 10}}), obs)
    assert not run.done("sync", st({"lag": 4}), obs) and run.done("sync", st({"lag": 0}), obs)
    assert not run.done("media", st({"media": {"starts_in": 30, "done": 0, "total": 5}}), obs)
    assert run.done("media", st({"media": {"starts_in": 0, "done": 5, "total": 5}}), obs)
    assert ("countdown", 30) in obs.events and ("progress", "sync", 3, 10) in obs.events


def test_status_script_against_a_fake_hub(tmp_path):
    hub = tmp_path / "yo-hub"
    hub.write_text('#!/bin/sh\n[ "$1 $2" = "status --json" ] && echo \'{"role":"leader","lag":0}\'\n')
    hub.chmod(0o755)
    n = config.Node("hub-1", "local", "local", bin=str(hub), run_as="", listen="127.0.0.1:1")
    got = run.probe(n)
    assert got == {"reachable": True, "healthy": False, "status": {"role": "leader", "lag": 0}}
    row = run.row(n)
    assert row["role"] == "leader" and row["reachable"] and not row["healthy"]
    assert "hub-1" in run.table([row])
    json.dumps(row)


@pytest.mark.parametrize("args", [["--all"], ["hub-2"], ["hub-2", "--plain"], ["hub-2", "--skip-leave"]])
def test_update_is_blocked(tmp_path, monkeypatch, args):
    cfg = tmp_path / "blocked.toml"
    cfg.write_text("")
    monkeypatch.setattr(cli.config, "load", lambda _: None)
    monkeypatch.setattr(cli.run, "Runner", lambda *a, **k: pytest.fail("ran a step"))
    with pytest.raises(SystemExit, match="blocked"):
        cli.main(["--config", str(cfg), "update", *args])


def plans(tmp_path):
    s = config.parse({"tailscale_tags": "tag:yo-node", "node": [
        {"id": "hub-1", "zone": "eu", "ssh": "root@192.0.2.10"},
        {"id": "hub-2", "zone": "us", "ssh": "admin@192.0.2.20"}]})
    n = cli.new_node(s, "root@192.0.2.30", "hub-3", "asia")
    return s, n


def test_add_never_copies_a_data_dir_from_another_node(tmp_path):
    s, n = plans(tmp_path)
    src = s.node("hub-1")
    plan = steps.add_plan(s, src, n, "yo-hub")
    assert not [st for st in plan if st.node.id != n.id and (src.data in st.script or "node.key" in st.script)]
    copied = plan + [steps.Step("node", "copy the data dir", src, f"tar -C {src.data}/murmur -c .", capture="state")]
    with pytest.raises(ValueError, match="Murmur state"):
        steps.copies_no_data_dir(copied, n)
    with pytest.raises(ValueError, match="Murmur state"):
        steps.copies_no_data_dir(plan + [steps.Step("node", "key", src, f"cat {src.data}/murmur/node.key")], n)


def run_join(tmp_path, state_files):
    """The join step's start script on a fake node: its data dir holds `state_files`; systemctl is a stub."""
    import subprocess
    s, n = plans(tmp_path)
    n.data = str(tmp_path / "data")
    state = tmp_path / "data" / "murmur"
    state.mkdir(parents=True)
    for name in state_files:
        (tmp_path / "data" / name).write_text("x")
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    (bin_dir / "systemctl").write_text("#!/bin/sh\necho systemctl \"$@\"\n")
    (bin_dir / "systemctl").chmod(0o755)
    script = steps.join(s.node("hub-1"), n)[1].script.replace("/run/yo-node", str(tmp_path / "run"))
    env = {"PATH": f"{bin_dir}:/usr/bin:/bin"}
    return subprocess.run(["sh", "-c", script], input="TOKEN", capture_output=True, text=True, env=env)


@pytest.mark.parametrize("files,why", [
    (["murmur/node.key"], "node.key without its data"),
    (["murmur/node.key", "murmur/synchronized.db", "murmur/restored-from-backup"], "restored from a backup"),
    (["restored-from-backup", "murmur/node.key", "murmur/synchronized.db"], "restored from a backup"),
])
def test_join_refuses_a_lost_or_restored_data_dir(tmp_path, files, why):
    done = run_join(tmp_path, files)
    assert done.returncode == 78 and why in done.stderr and "yo-hub remove hub-3" in done.stderr, done
    assert "systemctl" not in done.stdout, "nothing started"


def test_join_starts_a_member_and_joins_an_empty_dir(tmp_path):
    member = run_join(tmp_path / "a", ["murmur/node.key", "murmur/synchronized.db"])
    assert member.returncode == 0 and "already a member" in member.stdout, member
    fresh = run_join(tmp_path / "b", [])
    assert fresh.returncode == 0 and "systemctl restart" in fresh.stdout, fresh


@pytest.mark.parametrize("status,ok", [
    ('{"upgrade":{"safe":true,"blockers":[]}}', True),
    ('{"upgrade":{"safe":false,"blockers":["hub-3 (id 7, generation 1) is retired but still a member"]}}', False),
    ('{"role":"leader"}', False),
])
def test_update_refuses_unless_the_hub_says_it_is_safe(tmp_path, status, ok):
    import subprocess
    hub = tmp_path / "yo-hub"
    hub.write_text(f"#!/bin/sh\n[ \"$1 $2\" = \"status --json\" ] && echo '{status}'\n")
    hub.chmod(0o755)
    n = config.Node("hub-1", "local", "local", bin=str(hub), run_as="", listen="127.0.0.1:1")
    done = subprocess.run(["sh", "-c", steps.upgrade_check(n).script], capture_output=True, text=True)
    assert (done.returncode == 0) == ok, done
    if not ok:
        assert "refused: not safe to update now" in done.stderr, done
    if "retired" in status:
        assert "is retired but still a member" in done.stderr
