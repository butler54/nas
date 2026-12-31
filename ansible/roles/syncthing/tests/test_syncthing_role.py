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
  (tasks/main.yml refuses to converge devices/folders while they remain);
- the GUI binds exactly ONE address — the tailscale IP — and group_vars
  must not shadow the role-default folder/device tables;
- the identity seed is installed only as a complete pair (a lone cert.pem
  or key.pem fails the run before anything is written);
- folder type/paused are opt-in per folder, never forced;
- the stub assert and the probes run before any REST module call.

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
ANSIBLE_DIR = ROLE.parents[1]
GROUP_VARS = ANSIBLE_DIR / "inventory" / "group_vars" / "nas" / "main.yml"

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


def load_tasks(name="main"):
    return yaml.safe_load((ROLE / "tasks" / f"{name}.yml").read_text())


def load_group_vars():
    return yaml.safe_load(GROUP_VARS.read_text())


def find_task(tasks, key):
    for task in tasks:
        if key in task:
            return task
    raise AssertionError(f"no task using {key}")


def task_index(tasks, name):
    names = [t.get("name", "") for t in tasks]
    assert name in names, f"no task named {name!r}"
    return names.index(name)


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


def test_gui_binds_a_single_tailscale_address():
    gv = load_group_vars()
    # syncthing's GUI binds exactly ONE address; a comma list would make
    # config verification reject every API write. The tailscale IP covers
    # tailnet + local access and drops LAN exposure.
    assert gv["syncthing_gui_address"] == "{{ nas_tailscale_ip }}:8384"
    assert "," not in gv["syncthing_gui_address"]


def test_group_vars_do_not_shadow_role_defaults():
    gv = load_group_vars()
    # Group vars beat role defaults: if these keys existed here, the
    # capture tables in defaults/main.yml would be silently no-op'd.
    assert "syncthing_folders" not in gv
    assert "syncthing_devices" not in gv


def test_rest_calls_target_the_tailscale_ip():
    # The GUI no longer binds loopback, so every API call must reach it
    # via the tailscale IP (the modules' `host` defaults to 127.0.0.1).
    tasks = load_tasks()
    for module in ("benleppke.syncthing.syncthing_gui",
                   "benleppke.syncthing.syncthing_device",
                   "benleppke.syncthing.syncthing_folder",
                   "benleppke.syncthing.syncthing_options"):
        assert find_task(tasks, module)[module]["host"] == "{{ nas_tailscale_ip }}"

    wait = load_tasks("api-wait")
    assert find_task(wait, "ansible.builtin.wait_for")["ansible.builtin.wait_for"][
        "host"] == "{{ nas_tailscale_ip }}"
    probes = [t for t in wait if "ansible.builtin.uri" in t]
    assert len(probes) == 2
    for task in probes:
        mod = task["ansible.builtin.uri"]
        assert "{{ nas_tailscale_ip }}" in mod["url"]
        assert "127.0.0.1" not in mod["url"]
        # A just-restarted syncthing can accept TCP before serving the
        # API — the probes retry instead of racing it.
        assert task["retries"] == 12
        assert task["delay"] == 5
        assert task["until"]
    # The HTTPS probe keeps validate_certs false: the LE SAN is the ts.net
    # name while the API is reached by IP.
    https_mod = probes[0]["ansible.builtin.uri"]
    assert https_mod["url"].startswith("https://")
    assert https_mod["validate_certs"] is False


def test_identity_seed_is_installed_only_as_a_pair():
    tasks = load_tasks()
    guard = task_index(tasks, "Refuse a half-present device identity pair")
    # Guard sits after both stats, before either vault install, so a lone
    # cert.pem/key.pem fails the run and only a fully-missing pair is
    # ever installed (both present = no-op).
    assert guard > task_index(tasks, "Check for an existing device identity key")
    assert guard < task_index(
        tasks, "Install the device identity certificate from the vault (only when missing)")
    assert guard < task_index(
        tasks, "Install the device identity key from the vault (only when missing)")
    parity = tasks[guard]["ansible.builtin.assert"]["that"]
    assert parity == ["syncthing_cert_stat.stat.exists == syncthing_key_stat.stat.exists"]


def test_stub_assert_runs_before_any_rest_module_call():
    tasks = load_tasks()
    stub = task_index(tasks, "Refuse to converge against unfilled TODO-CAPTURE device IDs")
    assert stub < task_index(tasks, "Converge the GUI (bind address, TLS, admin credentials)")
    assert stub < task_index(
        tasks, "Ensure the peer devices exist")
    assert stub < task_index(tasks, "Ensure the shared folders exist")


def test_folder_type_and_paused_are_opt_in():
    tasks = load_tasks()
    mod = find_task(tasks, "benleppke.syncthing.syncthing_folder")[
        "benleppke.syncthing.syncthing_folder"]
    # Forcing type/paused would flip live receiveonly/paused folders;
    # omitted params are left untouched by the module.
    assert mod["type"] == "{{ item.type | default(omit) }}"
    assert mod["paused"] == "{{ item.paused | default(omit) }}"
    # ... and the defaults table never declares them.
    for folder in load_defaults()["syncthing_folders"]:
        assert "type" not in folder
        assert "paused" not in folder


def test_membership_guard_shape():
    tasks = load_tasks()
    guard = task_index(tasks, "Refuse malformed folder membership entries")
    assert guard < task_index(tasks, "Ensure the shared folders exist")
    task = tasks[guard]
    assert task["loop"] == "{{ syncthing_folders }}"
    assert task["ansible.builtin.assert"]["that"] == [
        "(item.devices | default([])) is not string",
        "(item.devices | default([])) is sequence",
    ]
    # The fail message must name the offending folder id.
    assert "{{ item.id }}" in task["ansible.builtin.assert"]["fail_msg"]


def test_gui_cert_drift_check():
    tasks = load_tasks()
    compare = task_index(tasks, "Compare the GUI certificate with the Tailscale certificate")
    # Post-converge: after the options module, nothing else writes certs.
    assert compare > task_index(tasks, "Converge global discovery and network options")
    stat_task = tasks[compare]["ansible.builtin.stat"]
    assert stat_task["checksum_algorithm"] == "sha256"
    assert tasks[compare]["loop"] == [
        "{{ syncthing_state_dir }}/https-cert.pem",
        "/etc/tailscale-certs/{{ tls_hostname }}.crt",
    ]
    verify = tasks[task_index(
        tasks, "Assert the GUI serves the current Tailscale certificate")]
    that = verify["ansible.builtin.assert"]["that"]
    assert that == [
        "syncthing_gui_cert_drift.results[0].stat.checksum "
        "== syncthing_gui_cert_drift.results[1].stat.checksum",
    ]
    # The message names the propagation mechanism.
    assert "syncthing-gui-cert.path" in verify["ansible.builtin.assert"]["fail_msg"]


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
        test_gui_binds_a_single_tailscale_address,
        test_group_vars_do_not_shadow_role_defaults,
        test_rest_calls_target_the_tailscale_ip,
        test_identity_seed_is_installed_only_as_a_pair,
        test_stub_assert_runs_before_any_rest_module_call,
        test_folder_type_and_paused_are_opt_in,
        test_membership_guard_shape,
        test_gui_cert_drift_check,
        test_capture_folder_table,
        test_capture_device_table,
    ):
        test()
    print("syncthing role self-check OK")


if __name__ == "__main__":
    main()
