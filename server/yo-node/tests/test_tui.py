import asyncio
from types import SimpleNamespace

import pytest

pytest.importorskip("textual")

from yo_node import config, steps, tui  # noqa: E402


def local(tmp_path):
    hub = tmp_path / "yo-hub"
    hub.write_text("#!/bin/sh\necho '{\"role\":\"follower\",\"lag\":0,\"sync\":{\"done\":2,\"total\":2}}'\n")
    hub.chmod(0o755)
    return config.parse({"node": [{"id": "hub-1", "zone": "z", "ssh": "local", "bin": str(hub), "run_as": "",
                                   "listen": "127.0.0.1:1"}]})


def test_board_runs_a_plan_and_shows_nodes(tmp_path):
    s = local(tmp_path)
    n = s.nodes[0]
    plan = [steps.Step("update", "say hello", n, "echo hello"), steps.Step("sync", "catch up", n, wait="sync")]

    async def go():
        app = tui.RunApp(s, plan, "test")
        async with app.run_test() as pilot:
            for _ in range(50):
                await pilot.pause(0.1)
                if app.state.get("sync") == "ok" and app.query_one("#nodes").row_count == 1:
                    break
            assert list(app.state.items()) == [("update", "ok"), ("sync", "ok")]
            assert app.query_one("#nodes").row_count == 1
            assert app.query_one("#sync").progress == 2

    asyncio.run(go())


def test_add_form_checks_its_fields(tmp_path, monkeypatch):
    monkeypatch.delenv("YO_NODE_TS_AUTHKEY", raising=False)
    monkeypatch.delenv("TS_AUTHKEY", raising=False)
    s = local(tmp_path)
    a = SimpleNamespace(source="hub-1", ssh="root@192.0.2.30", id="hub-9", zone="", plain=False, dry_run=False)

    async def go():
        app = tui.AddApp(s, a, "yo-hub")
        async with app.run_test() as pilot:
            await pilot.pause(0.2)
            await pilot.click("#start")
            await pilot.pause(0.1)
            assert "zone" in str(app.screen.query_one("#error").render())
            assert not app.plan  # nothing runs before the form is complete

    asyncio.run(go())
