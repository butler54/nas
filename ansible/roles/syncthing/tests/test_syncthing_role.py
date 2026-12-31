#!/usr/bin/env python3
"""Self-check for the syncthing role's systemd unit templates and data model.

Renders both templates with the pinned values (mirroring
inventory/group_vars/nas/main.yml and the role defaults) and pins:

- the renewal-propagation contract: the path unit watches the .key (the
  last file tls/renew.sh renames into place), and the oneshot service
  copies the pair into the state dir before restarting syncthing;
- the capture-verbatim folder/device tables from
  docs/capture/nas-state-20261231.txt, including the TODO-CAPTURE
  REPLACE-WITH-FULL-ID stubs the orchestrator must fill from the live host
  (tasks/main.yml refuses to converge devices/folders while they remain).

Run directly (python3 tests/test_syncthing_role.py) or via pytest.
"""

import sys
from pathlib import Path

import yaml

try:
    import jinja2
except ImportError:
    sys.exit("jinja2 is required to render the unit templates; "
             "run with the same python that runs ansible-playbook")

ROLE = Path(__file__).resolve().parents[1]

# Pinned values — mirror inventory/group_vars/nas/main.yml and the live
# capture. If group_vars changes, this test must be updated too, which is
# the point: the rendered contract is pinned, not inferred.
VARS = {
    "syncthing_user": "syncthing",
    "syncthing_state_dir": "/home/syncthing/.local/state/syncthing",
    "tls_hostname": "nas.story-beta.ts.net",
}


def render(name):
    env = jinja2.Environment(
        loader=jinja2.FileSystemLoader(ROLE / "templates"),
        keep_trailing_newline=True,
        undefined=jinja2.StrictUndefined,
    )
    return env.get_template(name).render(**VARS)


def load_defaults():
    return yaml.safe_load((ROLE / "defaults" / "main.yml").read_text())


def test_path_unit_shape():
    unit = render("syncthing-gui-cert.path.j2")
    # Watch the KEY: renew.sh renames the .crt into place first and the
    # .key last, so a key-change trigger guarantees both files are fresh.
    assert "PathChanged=/etc/tailscale-certs/nas.story-beta.ts.net.key" in unit
    assert "WantedBy=multi-user.target" in unit


def test_service_unit_shape():
    unit = render("syncthing-gui-cert.service.j2")
    assert "Type=oneshot" in unit
    execstarts = [l.removeprefix("ExecStart=")
                  for l in unit.splitlines() if l.startswith("ExecStart=")]
    # Order matters: cert, then key, then the restart — so Syncthing never
    # starts on a torn pair, and only restarts when it was running.
    assert execstarts == [
        "/usr/bin/install -o syncthing -m 0600 /etc/tailscale-certs/"
        "nas.story-beta.ts.net.crt "
        "/home/syncthing/.local/state/syncthing/https-cert.pem",
        "/usr/bin/install -o syncthing -m 0600 /etc/tailscale-certs/"
        "nas.story-beta.ts.net.key "
        "/home/syncthing/.local/state/syncthing/https-key.pem",
        "/bin/systemctl try-restart syncthing@syncthing.service",
    ]


def test_capture_folder_table():
    folders = load_defaults()["syncthing_folders"]
    # The sanitized capture lists 11 folder rows (the brief's "10" excludes
    # the auto-created Default Folder) — pin the ids verbatim.
    assert [f["id"] for f in folders] == [
        "cohrf-mzys2", "default", "digital-assets", "hpits-wmfnr",
        "npbhs-xjtxo", "personal", "steph", "umpuw-m9rb4",
        "visas", "wuart-mxeyw", "z6sz5-fbrkp",
    ]
    by_id = {f["id"]: f for f in folders}
    assert by_id["cohrf-mzys2"]["label"] == "security"
    assert by_id["default"]["label"] == "Default Folder"
    assert by_id["default"]["path"] == "/home/{{ syncthing_user }}/Sync"
    assert by_id["z6sz5-fbrkp"]["label"] == "Photos"
    assert by_id["z6sz5-fbrkp"]["path"] == "{{ nas_data_mount }}/syncthing/Photos"
    # Folders the capture shows label-less converge an explicit empty label.
    for fid in ("digital-assets", "personal", "steph", "visas"):
        assert by_id[fid]["label"] == ""
    # Every folder carries a devices list: empty = TODO-CAPTURE (existing
    # membership preserved); filled = converge to exactly that membership.
    for folder in folders:
        assert isinstance(folder["devices"], list)


def test_capture_device_table():
    defaults = load_defaults()
    # 4 peers per the sanitized capture: 3 named (truncated ID prefixes
    # preserved) plus one fully-TODO entry; the local device ID is stubbed
    # the same way. All must carry the REPLACE-WITH-FULL-ID marker that
    # tasks/main.yml asserts against before converging devices/folders.
    devices = defaults["syncthing_devices"]
    assert [d["name"] for d in devices[:3]] == [
        "chbutler-mac", "donnager", "Santiago"]
    assert len(devices) == 4
    for device in devices:
        assert "REPLACE-WITH-FULL-ID" in device["id"]
    assert defaults["syncthing_my_device_id"].startswith("HLHGDQO-")
    assert "REPLACE-WITH-FULL-ID" in defaults["syncthing_my_device_id"]


def main():
    for test in (
        test_path_unit_shape,
        test_service_unit_shape,
        test_capture_folder_table,
        test_capture_device_table,
    ):
        test()
    print("syncthing role self-check OK")


if __name__ == "__main__":
    main()
