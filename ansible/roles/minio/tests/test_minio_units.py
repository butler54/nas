#!/usr/bin/env python3
"""Self-check for the minio role's systemd unit templates.

Renders both templates with the pinned values and asserts the contract
with tls/patch-minio-unit.sh: the rendered container unit must carry the
read-only certs volume and --certs-dir exactly as the patcher greps for
them, so its weekly re-patch stays a no-op. Also pins the structural
shape of the live units (Type=forking, BindsTo direction, pidfile
cleanup, one-line ExecStart) and the capture-verbatim support files.

Run directly (python3 tests/test_minio_units.py) or via pytest.
"""

import sys
from pathlib import Path

try:
    import jinja2
except ImportError:
    sys.exit("jinja2 is required to render the unit templates; "
             "run with the same python that runs ansible-playbook")

ROLE = Path(__file__).resolve().parents[1]

# Pinned values — mirror group_vars/nas/main.yml, defaults/main.yml and
# vault placeholders. If group_vars changes, this test must be updated too,
# which is the point: the rendered contract is pinned, not inferred.
VARS = {
    "minio_user": "s3",
    "minio_uid": 994,
    "minio_gid": 100,
    "minio_certs_dir": "/etc/tailscale-certs/minio",
    "minio_image": "cgr.dev/chainguard/minio@sha256:b0fc52c15a40ea904b64ee10dbc6a4c2031c7244b3b73c9c4147f05ae712e6f5",
    "minio_data_dir": "/srv/dev-disk-by-uuid-b2ba6950-2f88-441c-b297-959b469c8b9c/s3",
    "minio_api_port": 9000,
    "minio_console_port": 9001,
    "minio_server_url": "https://nas.story-beta.ts.net:9000",
    "minio_browser_redirect_url": "https://nas.story-beta.ts.net:9001",
    "minio_tls_hostname": "nas.story-beta.ts.net",
    "minio_root_user": "admin",
    "minio_root_password": "<vault>",
}


def render(name):
    env = jinja2.Environment(
        loader=jinja2.FileSystemLoader(ROLE / "templates"),
        keep_trailing_newline=True,
        undefined=jinja2.StrictUndefined,
    )
    return env.get_template(name).render(**VARS)


def test_patcher_stays_a_no_op():
    # patch-minio-unit.sh exits 0 ("already carries") only when BOTH the
    # space-delimited volume argument and the certs-dir flag are present
    # in the unit file as written; it must never find a reason to patch.
    # Inkling review #7: also pin single-occurrence — a second, non-:ro
    # certs volume would silently defeat the mount (podman keeps the last).
    unit = render("container-minio-app.service.j2")
    assert unit.count(" -v /etc/tailscale-certs/minio:/certs:ro ") == 1
    assert unit.count("--certs-dir /certs") == 1
    assert ":/certs:" not in unit.replace("/etc/tailscale-certs/minio:/certs:ro", "", 1)
    assert "--certs-dir" in unit


def test_container_unit_shape():
    unit = render("container-minio-app.service.j2")
    execstart = next(l for l in unit.splitlines() if l.startswith("ExecStart="))
    # one line — systemd does not wrap ExecStart, and the patcher's
    # regex anchor expects the /data volume followed by whitespace
    assert execstart.count("\n") == 0
    for needle in (
        "--conmon-pidfile %t/container-minio-app.pid",
        "--cidfile %t/container-minio-app.ctr-id",
        "--cgroups=no-conmon",
        "--pod-id-file %t/pod-minio.pod-id",
        "-d --replace --pull=never",
        "-u 994:100",
        "cgr.dev/chainguard/minio@sha256:b0fc52c15a40ea904b64ee10dbc6a4c2031c7244b3b73c9c4147f05ae712e6f5",
        "-e MINIO_ROOT_USER=admin",
        "-e MINIO_ROOT_PASSWORD=<vault>",
        "-e MINIO_SERVER_URL=https://nas.story-beta.ts.net:9000",
        "-e MINIO_BROWSER_REDIRECT_URL=https://nas.story-beta.ts.net:9001",
        "-v /srv/dev-disk-by-uuid-b2ba6950-2f88-441c-b297-959b469c8b9c/s3:/data/",
        "-v /etc/minio-resolv.conf:/etc/resolv.conf:ro",
        "-v /etc/minio-hosts:/etc/hosts:ro",
        'server /data/ --address ":9000" --console-address ":9001" --certs-dir /certs',
    ):
        assert needle in execstart, needle
    for directive in (
        "BindsTo=pod-minio.service",
        "After=pod-minio.service",
        "RequiresMountsFor=/srv/dev-disk-by-uuid-b2ba6950-2f88-441c-b297-959b469c8b9c/s3",
        "Type=forking",
        "PIDFile=%t/container-minio-app.pid",
        "Restart=on-failure",
        "TimeoutStopSec=70",
        "WantedBy=multi-user.target",
    ):
        assert directive in unit, directive


def test_pod_unit_shape():
    unit = render("pod-minio.service.j2")
    create = next(l for l in unit.splitlines() if "pod create" in l)
    for needle in (
        "--infra-conmon-pidfile %t/pod-minio.pid",
        "--pod-id-file %t/pod-minio.pod-id",
        "--name=minio",
        "-p 9000:9000 -p 9001:9001",
        "--replace",
    ):
        assert needle in create, needle
    for directive in (
        "ExecStartPre=/bin/rm -f %t/pod-minio.pod-id %t/pod-minio.pid",
        "ExecStart=/usr/bin/podman pod start --pod-id-file %t/pod-minio.pod-id",
        "ExecStop=/usr/bin/podman pod stop --ignore --pod-id-file %t/pod-minio.pod-id",
        "ExecStopPost=/usr/bin/podman pod rm --ignore -f --pod-id-file %t/pod-minio.pod-id",
        "Type=forking",
        "PIDFile=%t/pod-minio.pid",
        "WantedBy=multi-user.target",
    ):
        assert directive in unit, directive
    # Dependency direction: only the container binds to the pod. If the pod
    # unit ever referenced the container unit, `systemctl start pod-minio`
    # would pull the container in and the role's explicit starts would mask
    # a broken dependency graph.
    assert "container-minio" not in unit


def test_support_files_capture_verbatim():
    hosts = (ROLE / "files" / "minio-hosts").read_text()
    # tab-separated, capture doc verbatim: the container-local names and
    # the pinned tailnet name (MagicDNS is unreachable from the bridge)
    assert "127.0.0.1\tminio-app" in hosts
    assert "100.102.229.31\tnas.story-beta.ts.net" in hosts
    resolv = (ROLE / "files" / "minio-resolv.conf").read_text()
    assert "nameserver 100.100.100.100" in resolv
    assert "search story-beta.ts.net" in resolv


def main():
    for test in (
        test_patcher_stays_a_no_op,
        test_container_unit_shape,
        test_pod_unit_shape,
        test_support_files_capture_verbatim,
    ):
        test()
    print("minio unit self-check OK")


if __name__ == "__main__":
    main()
