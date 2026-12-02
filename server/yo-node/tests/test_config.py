import tomllib

import pytest

from yo_node import config

RAW = {
    "voters": 5,
    "limits": {"new_contacts_per_day": 7},
    "modules": {"support": True},
    "node": [
        {"id": "hub-1", "zone": "eu", "ssh": "root@192.0.2.10"},
        {"id": "hub-2", "zone": "us", "ssh": "admin@192.0.2.20", "mesh": "198.51.100.2:7400", "reboot": "04:30"},
    ],
}


def settings():
    return config.parse(RAW)


def test_defaults_and_staggered_reboots():
    s = settings()
    one, two = s.nodes
    assert one.mesh == "hub-1:7400" and one.mesh_listen == "0.0.0.0:7400"
    assert one.reboot == "03:00" and two.reboot == "04:30"
    third = config.fill(s, config.Node(id="hub-3", zone="asia", ssh="root@192.0.2.30"), 2)
    assert third.reboot == "03:40"
    assert not one.sudo and two.sudo and not config.Node("hub-4", "x", "local").sudo


@pytest.mark.parametrize("node", [
    {"id": "node-1", "zone": "eu", "ssh": "x"},
    {"id": "hub-1024", "zone": "eu", "ssh": "x"},
    {"id": "hub-1", "zone": "EU!", "ssh": "x"},
    {"id": "hub-1", "zone": "eu", "ssh": "x", "reboot": "25:00"},
])
def test_rejects_bad_nodes(node):
    with pytest.raises(SystemExit):
        config.parse({"node": [node]})


def test_hub_toml():
    s = settings()
    hub = tomllib.loads(config.hub_toml(s, s.nodes[0]))
    assert hub["listen"] == "127.0.0.1:8080"
    assert hub["limits"] == {"accounts_per_ip_per_day": 10, "new_contacts_per_day": 7,
                             "storage_per_user": 1073741824}
    assert hub["mail"] == {"enabled": True} and hub["support"] == {"enabled": True}
    assert hub["push"] == {"enabled": False}
    assert "node" not in hub and "tables" not in hub  # Yo only


def test_murmur_toml_matches_repo_tables():
    s = settings()
    new = config.fill(s, config.Node(id="hub-3", zone="asia", ssh="root@192.0.2.30"), 2)
    m = tomllib.loads(config.murmur_toml(s, new, s.nodes + [new]))
    assert m["node"] == {"id": "hub-3", "zone": "asia", "listen": "0.0.0.0:7400",
                         "data_dir": "/var/lib/yo/murmur", "key": "node.key"}
    assert m["cluster"] == {"voters": 5, "seeds": ["hub-1:7400", "198.51.100.2:7400"]}
    repo = tomllib.loads(config.TABLES.read_text())
    assert m["tables"] == repo["tables"]  # the shared table list, unchanged


def test_unit_passes_every_key_as_credential():
    n = settings().nodes[0]
    u = config.unit(n)
    for key, var in config.KEYS.items():
        assert f"LoadCredential={key}:/etc/yo/{key}" in u and f"{var}=%d/{key}" in u
    assert "ExecStart=/opt/yo/yo-hub --config /etc/yo/hub.toml" in u and "User=yo" in u
    assert "EnvironmentFile=-/run/yo-node/join.env" in u


def test_unit_does_not_restart_a_node_murmur_refused_for_good():
    u = config.unit(settings().nodes[0])
    assert "Restart=always" in u and "RestartPreventExitStatus=78" in u


def test_config_lookup(tmp_path, monkeypatch):
    monkeypatch.chdir(tmp_path)
    monkeypatch.delenv("YO_NODE_CONFIG", raising=False)
    monkeypatch.setenv("HOME", str(tmp_path))
    assert config.load().nodes == []
    (tmp_path / "yo-node.toml").write_text('[[node]]\nid = "hub-0"\nzone = "eu"\nssh = "local"\n')
    assert config.load().nodes[0].id == "hub-0"
    with pytest.raises(SystemExit):
        config.load("missing.toml")
