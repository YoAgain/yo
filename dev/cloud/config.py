#!/usr/bin/env python3
"""Write one hub's murmur.toml and hub.toml, the way dev/murmur-local.sh does, for a host with its own address.

    config.py TEMPLATE OUT_DIR INDEX LISTEN_IP MURMUR_PORT HUB_PORT DATA_DIR SEEDS(comma list or "")
"""
import json, pathlib, re, sys

template, out, index, ip, mport, hport, data_dir, seeds = sys.argv[1:]
cluster = "[cluster]" + pathlib.Path(template).read_text().split("[cluster]", 1)[1]
seed_list = [s for s in seeds.split(",") if s]
cluster, hits = re.subn(r"(?m)^seeds\s*=.*$", "seeds  = " + json.dumps(seed_list), cluster, count=1)
if hits != 1:
    sys.exit("template has no [cluster] seeds line")
out = pathlib.Path(out)
out.mkdir(parents=True, exist_ok=True)
(out / "murmur.toml").write_text(f"""[node]
id = "hub-{index}"
zone = "zone-{index}"
listen = "{ip}:{mport}"
data_dir = {json.dumps(data_dir)}
key = "node.key"

{cluster}""")
(out / "hub.toml").write_text(f"""listen = "{ip}:{hport}"
[mail]
enabled = true
[support]
enabled = true
""")
