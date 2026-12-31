#!/usr/bin/env python3
"""Self-check for the syncthing role's systemd unit templates and data model.

Renders both templates with the pinned values (mirroring
inventory/group_vars/nas/main.yml and the role defaults) and pins:

- the renewal-propagation contract: the path unit watches the .key (the
  last file tls/renew.sh renames into place), and the oneshot service
  copies the pair into the state dir before restarting syncthing;
- the unverified folder/device tables (TODO-CAPTURE pending capture from
  the live host — docs/capture/nas-state-20261231.txt contains no syncthing
  folder or device rows, only the GUI address line), including the
  REPLACE-WITH-FULL-ID stubs and the TODO-CAPTURE 4th-peer name the
  orchestrator must fill (tasks/main.yml refuses to converge devices and
  folders while they remain);
- the GUI binds exactly ONE address — the tailscale IP — and group_vars
  must not shadow the role-default folder/device tables;
- the API-wait/converge path is bind-agnostic (tries the tailscale IP
  and loopback, REST modules speak to the probed syncthing_api_host),
  authenticates each candidate with the config.xml API key and verifies
  the response myID against syncthing_my_device_id before selecting it,
  stops trying candidates once one authenticates, and survives check
  mode (pre-seeded facts, gated probes/assert);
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


def test_rest_calls_use_the_probed_api_host():
    # The GUI may bind either the tailscale IP (converged host) or
    # loopback (a rebuilt host regenerates config.xml with syncthing's
    # default bind until the GUI converge rewrites it). api-wait.yml
    # authenticates the candidates and records the selected one in
    # syncthing_api_host; every REST module call must speak to that fact,
    # not to a hardcoded address.
    tasks = load_tasks()
    for module in ("benleppke.syncthing.syncthing_gui",
                   "benleppke.syncthing.syncthing_device",
                   "benleppke.syncthing.syncthing_folder",
                   "benleppke.syncthing.syncthing_options"):
        mod = find_task(tasks, module)[module]
        assert mod["host"] == "{{ syncthing_api_host }}"
        assert mod["tls"] == "{{ syncthing_api_tls | bool }}"
        assert mod["validate_certs"] is False

    wait = load_tasks("api-wait")
    candidate = load_tasks("api-wait-candidate")
    defaults = load_defaults()

    # Both candidate addresses are tried, tailscale IP first (the
    # converged bind), loopback second (the rebuild default).
    assert defaults["syncthing_api_candidate_hosts"] == [
        "{{ nas_tailscale_ip }}", "127.0.0.1"]
    # Plaintext HTTP is loopback-only: the API key never leaves the host.
    assert defaults["syncthing_api_plaintext_hosts"] == [
        "127.0.0.1", "::1"]

    # The candidate loop is gated on the selection fact, so once one
    # endpoint authenticates the remaining candidates do no work — in
    # particular no wait_for burns the full timeout on a closed port.
    include = wait[task_index(
        wait, "Discover and authenticate the API endpoint")]
    assert include["ansible.builtin.include_tasks"] == "api-wait-candidate.yml"
    assert include["loop"] == "{{ syncthing_api_candidate_hosts }}"
    assert any("syncthing_api_selected" in str(c)
               for c in include["when"])
    for task in candidate:
        when = task.get("when", [])
        conditions = [when] if isinstance(when, str) else when
        assert any("syncthing_api_selected" in str(c) for c in conditions), \
            task["name"]

    # The API key is read from config.xml in the privileged context and
    # never logged; the unauthenticated health endpoint is not trusted.
    slurp = wait[task_index(wait, "Read config.xml for the API key")]
    assert slurp["ansible.builtin.slurp"]["src"] == \
        "{{ syncthing_state_dir }}/config.xml"
    assert slurp["no_log"] is True
    assert slurp["failed_when"] is False
    assert "regex_findall" in slurp["until"]
    key_fact = wait[task_index(
        wait, "Extract the API key used to authenticate candidate endpoints")]
    assert key_fact["no_log"] is True
    assert "regex_findall" in \
        key_fact["ansible.builtin.set_fact"]["syncthing_api_key"]
    for name in ("api-wait", "api-wait-candidate"):
        text = (ROLE / "tasks" / f"{name}.yml").read_text()
        assert "/rest/noauth/health" not in text

    wait_task = find_task(candidate, "ansible.builtin.wait_for")
    port_wait = wait_task["ansible.builtin.wait_for"]
    assert port_wait["host"] == "{{ item }}"
    assert port_wait["timeout"] == "{{ syncthing_api_wait_timeout }}"
    # One wait_for per candidate, not a loop over all candidates: the
    # candidate file is included once per candidate instead.
    assert "loop" not in wait_task
    # A candidate that is not listening is expected, not a failure —
    # the fail-loudly assert reports when NO candidate authenticates.
    assert wait_task["failed_when"] is False

    probes = [t for t in candidate if "ansible.builtin.uri" in t]
    assert len(probes) == 2
    for task in probes:
        mod = task["ansible.builtin.uri"]
        assert "{{ item }}" in mod["url"]
        assert "/rest/system/status" in mod["url"]
        assert "noauth" not in mod["url"]
        assert mod["headers"]["X-API-Key"] == "{{ syncthing_api_key }}"
        assert task["no_log"] is True
        # A just-restarted syncthing can accept TCP before serving the
        # API — the probes retry instead of racing it.
        assert task["retries"] == 12
        assert task["delay"] == 5
        assert task["until"]
        assert task["failed_when"] is False
        # A 200 that merely accepts the key is not identity: the
        # responder must report this host's expected device ID.
        assert "json.myID" in task["until"]
        assert "syncthing_my_device_id" in task["until"]
    # The HTTPS probe keeps validate_certs false: the LE SAN is the ts.net
    # name while the API is reached by IP. The response myID, not the
    # certificate or the bare 200, authenticates the endpoint.
    https_mod = probes[0]["ansible.builtin.uri"]
    assert https_mod["url"].startswith("https://")
    assert https_mod["validate_certs"] is False
    # The HTTP probe only runs when HTTPS did not answer, and only for a
    # loopback candidate (plaintext credentials never cross the network).
    when = probes[1]["when"]
    assert any("syncthing_candidate_https_probe" in str(c) for c in when)
    assert any("syncthing_api_plaintext_hosts" in str(c) for c in when)

    # Selection is recorded only from an authenticated 200, and the
    # selection fact stops the remaining candidates.
    https_select = candidate[task_index(
        candidate, "Select {{ item }} (HTTPS)")]
    assert https_select["ansible.builtin.set_fact"] == {
        "syncthing_api_host": "{{ item }}",
        "syncthing_api_tls": True,
        "syncthing_api_selected": True,
    }
    assert any("syncthing_candidate_https_probe.status" in str(c)
               for c in https_select["when"])
    assert any("syncthing_candidate_https_probe.json.myID" in str(c)
               and "syncthing_my_device_id" in str(c)
               for c in https_select["when"])
    http_select = candidate[task_index(
        candidate, "Select {{ item }} (loopback HTTP)")]
    assert http_select["ansible.builtin.set_fact"] == {
        "syncthing_api_host": "{{ item }}",
        "syncthing_api_tls": False,
        "syncthing_api_selected": True,
    }
    assert any("syncthing_candidate_http_probe.status" in str(c)
               for c in http_select["when"])
    assert any("syncthing_candidate_http_probe.json.myID" in str(c)
               and "syncthing_my_device_id" in str(c)
               for c in http_select["when"])

    # api-wait.yml runs twice per converge, so the selection must be
    # reset at the start of each pass or the post-restart re-probe would
    # be skipped.
    reset = wait[task_index(
        wait, "Reset the API endpoint selection for this discovery pass")]
    assert reset["ansible.builtin.set_fact"] == {
        "syncthing_api_selected": False}


def test_probe_verifies_server_device_id():
    # A process that accepts the API key and returns 200 is not thereby
    # the Syncthing API: the response must carry this host's expected
    # device ID (myID) both for the retry loop and for selection, or the
    # candidate is never recorded in syncthing_api_host and the module
    # calls never send it the GUI password hash.
    candidate = load_tasks("api-wait-candidate")
    for probe in ("syncthing_candidate_https_probe",
                  "syncthing_candidate_http_probe"):
        task = next(t for t in candidate
                    if t.get("register") == probe)
        assert "json.myID" in task["until"]
        assert "syncthing_my_device_id" in task["until"]
    for name, probe in (("Select {{ item }} (HTTPS)",
                         "syncthing_candidate_https_probe"),
                        ("Select {{ item }} (loopback HTTP)",
                         "syncthing_candidate_http_probe")):
        select = candidate[task_index(candidate, name)]
        assert any(f"{probe}.json.myID" in str(c)
                   and "syncthing_my_device_id" in str(c)
                   for c in select["when"])


def test_api_wait_is_check_mode_safe():
    # ansible.builtin.wait_for and ansible.builtin.uri do not support
    # check mode and are SKIPPED under --check (verified against
    # ansible-core 2.22: neither module passes supports_check_mode). The
    # old api-wait.yml claimed the probes "run for real in check mode"
    # and left syncthing_api_tls unset, so --check --diff died on the
    # fail-loudly assert. Now the facts are pre-seeded and every probe /
    # the assert are gated out of check mode, so a --check run on a
    # converged host completes.
    wait = load_tasks("api-wait")
    preseed = wait[task_index(
        wait, "Pre-seed the API endpoint facts for check mode")]
    assert preseed["when"] == "ansible_check_mode"
    facts = preseed["ansible.builtin.set_fact"]
    assert facts["syncthing_api_host"] == "{{ nas_tailscale_ip }}"
    assert facts["syncthing_api_tls"] == "{{ syncthing_gui_tls | bool }}"

    # Everything that needs probe results is gated out of check mode.
    gated = (
        "Reset the API endpoint selection for this discovery pass",
        "Read config.xml for the API key",
        "Extract the API key used to authenticate candidate endpoints",
        "Assert the API key was read from config.xml",
        "Discover and authenticate the API endpoint",
        "Fail loudly unless an authenticated API endpoint was found",
    )
    for name in gated:
        when = wait[task_index(wait, name)]["when"]
        conditions = [when] if isinstance(when, str) else when
        assert "not ansible_check_mode" in conditions, name


def test_stub_assert_rejects_placeholder_names_too():
    # IDs are not enough: the 4th peer is literally NAMED TODO-CAPTURE,
    # and converging a device with that placeholder name would silently
    # succeed. The assert must reject the marker in names as well.
    tasks = load_tasks()
    stub = tasks[task_index(
        tasks, "Refuse to converge against unfilled TODO-CAPTURE device IDs")]
    that = stub["ansible.builtin.assert"]["that"]
    assert "'REPLACE-WITH-FULL-ID' not in syncthing_my_device_id" in that
    assert any("map(attribute='id')" in c for c in that)
    assert any("map(attribute='name')" in c
               and "TODO-CAPTURE" in c for c in that)
    # The fail message must name both marker kinds.
    assert "REPLACE-WITH-FULL-ID" in stub["ansible.builtin.assert"]["fail_msg"]
    assert "TODO-CAPTURE" in stub["ansible.builtin.assert"]["fail_msg"]


def test_uid_assert_is_guarded():
    # getent returns [password, uid, gid, gecos, home, shell], so [1] is
    # the UID; [2] is the primary GID and would compare the wrong field.
    # The condition must also short-circuit: dereferencing
    # getent_passwd[syncthing_user][1] for a MISSING account raises a
    # raw Jinja error before fail_msg can render. A single `and`
    # expression guards the dereference behind the `in` membership test,
    # so the assert fails with its actionable message instead.
    tasks = load_tasks()
    assert_that = tasks[task_index(
        tasks, "Assert the syncthing account matches the pinned uid")][
        "ansible.builtin.assert"]["that"]
    assert len(assert_that) == 1
    condition = assert_that[0]
    assert "syncthing_user in syncthing_getent.getent_passwd" in condition
    assert " and " in condition
    assert "getent_passwd[syncthing_user][1] | int == syncthing_uid | int" in condition
    assert "getent_passwd[syncthing_user][2]" not in condition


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
    compare = task_index(tasks, "Compare the GUI TLS pair with the Tailscale pair")
    # Post-converge: after the options module, nothing else writes certs.
    assert compare > task_index(tasks, "Converge global discovery and network options")
    stat_task = tasks[compare]["ansible.builtin.stat"]
    assert stat_task["checksum_algorithm"] == "sha256"
    # BOTH halves are compared — a torn or stale https-key.pem must not
    # pass silently while the cert half matches.
    assert tasks[compare]["loop"] == [
        "{{ syncthing_state_dir }}/https-cert.pem",
        "/etc/tailscale-certs/{{ tls_hostname }}.crt",
        "{{ syncthing_state_dir }}/https-key.pem",
        "/etc/tailscale-certs/{{ tls_hostname }}.key",
    ]
    verify = tasks[task_index(
        tasks, "Assert the GUI serves the current Tailscale pair")]
    that = verify["ansible.builtin.assert"]["that"]
    assert that == [
        "syncthing_gui_cert_drift.results[0].stat.checksum "
        "== syncthing_gui_cert_drift.results[1].stat.checksum",
        "syncthing_gui_cert_drift.results[2].stat.checksum "
        "== syncthing_gui_cert_drift.results[3].stat.checksum",
    ]
    # The message names the propagation mechanism and both halves.
    fail_msg = verify["ansible.builtin.assert"]["fail_msg"]
    assert "syncthing-gui-cert.path" in fail_msg
    assert "https-key.pem" in fail_msg


def test_unverified_folder_table():
    folders = load_defaults()["syncthing_folders"]
    # NOT capture-verbatim: docs/capture/nas-state-20261231.txt contains
    # no syncthing folder rows at all, so this table is an unconverged
    # guess pending capture from the live host — 11 entries, ids pinned so
    # the first converge against the live host shows the diff.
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


def test_unverified_device_table():
    defaults = load_defaults()
    # NOT capture-verbatim: the sanitized capture contains no device rows
    # (only the GUI address line), so this table is an unconverged guess
    # pending capture: 3 named peers plus one fully-TODO entry; the local
    # device ID is stubbed the same way. All must carry the
    # REPLACE-WITH-FULL-ID marker that tasks/main.yml asserts against
    # before converging devices/folders — and the 4th peer carries the
    # TODO-CAPTURE NAME marker the stub assert rejects too.
    devices = defaults["syncthing_devices"]
    assert [d["name"] for d in devices[:3]] == [
        "chbutler-mac", "donnager", "Santiago"]
    assert len(devices) == 4
    for device in devices:
        assert "REPLACE-WITH-FULL-ID" in device["id"]
    assert devices[3]["name"] == "TODO-CAPTURE"
    assert defaults["syncthing_my_device_id"].startswith("HLHGDQO-")
    assert "REPLACE-WITH-FULL-ID" in defaults["syncthing_my_device_id"]


def main():
    for test in (
        test_path_unit_shape,
        test_service_unit_shape,
        test_gui_binds_a_single_tailscale_address,
        test_group_vars_do_not_shadow_role_defaults,
        test_rest_calls_use_the_probed_api_host,
        test_probe_verifies_server_device_id,
        test_api_wait_is_check_mode_safe,
        test_uid_assert_is_guarded,
        test_identity_seed_is_installed_only_as_a_pair,
        test_stub_assert_runs_before_any_rest_module_call,
        test_stub_assert_rejects_placeholder_names_too,
        test_folder_type_and_paused_are_opt_in,
        test_membership_guard_shape,
        test_gui_cert_drift_check,
        test_unverified_folder_table,
        test_unverified_device_table,
    ):
        test()
    print("syncthing role self-check OK")


if __name__ == "__main__":
    main()
