#!/usr/bin/env python3
"""Self-check for the omv role's filter plugin.

Run directly (python3 tests/test_omv_filters.py) or via pytest.
"""

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "filter_plugins"))

from omv_filters import omv_deep_match, omv_merge_write, omv_without  # noqa: E402


def test_deep_match():
    # subset match — extra keys in current are ignored
    assert omv_deep_match({"a": 1}, {"a": 1, "b": 2})
    # missing key / missing object -> differing
    assert not omv_deep_match({"a": 1}, {"b": 1})
    assert not omv_deep_match({"ntp": {}}, {})
    # value or type drift -> differing (JSON types survive from_json)
    assert not omv_deep_match({"a": 1}, {"a": "1"})
    assert not omv_deep_match({"a": True}, {"a": 1})
    # nested dicts recurse
    assert omv_deep_match({"ntp": {"enable": True}}, {"ntp": {"enable": True, "clients": ""}})
    assert not omv_deep_match({"ntp": {"enable": True}}, {"ntp": {"enable": False}})
    # lists: order-insensitive, length must match, elements subset-compare
    assert omv_deep_match(
        [{"privilege": [{"name": "chris", "perms": 7}]}],
        [{"extra": 1, "privilege": [{"perms": 7, "name": "chris"}]}],
    )
    assert not omv_deep_match([{"n": 1}], [{"n": 1}, {"n": 2}])
    assert not omv_deep_match([{"n": 1}], [{"n": 2}])
    assert omv_deep_match([], [])
    # scalars
    assert omv_deep_match("auto", "auto")
    assert not omv_deep_match("auto", "none")


def test_without():
    # omv_without strips a nested path and never mutates the input
    email = {"enable": True, "authentication": {"username": "apikey", "password": "secret"}}
    stripped = omv_without(email, "authentication.password")
    assert stripped == {"enable": True, "authentication": {"username": "apikey"}}
    assert email["authentication"]["password"] == "secret"
    # top-level path
    share = {"uuid": "u", "name": "photos"}
    assert omv_without(share, "uuid") == {"name": "photos"}
    # missing path is a no-op that still returns a deep copy
    assert omv_without(share, "authentication.password") == share
    assert omv_without(share, "authentication.password") is not share
    nested = {"a": {"b": [1, 2]}}
    out = omv_without(nested, "x.y")
    out["a"]["b"].append(3)
    assert nested["a"]["b"] == [1, 2]


def test_merge_write_keeps_current_keys():
    # Singleton writes go through Config.set, which builds the DB element
    # from the payload alone — current keys absent from desired (smb/nfs
    # `shares` children, smartmontools monitor devices) must survive.
    current = {
        "enable": True,
        "workgroup": "WORKGROUP",
        "loglevel": 0,
        "shares": {"share": [{"uuid": "s1", "enable": True}]},
        "monitor": {"device": ["/dev/sda", "/dev/sdb"]},
    }
    desired = {"enable": False, "loglevel": 1}
    payload = omv_merge_write(current, desired)
    assert payload == {
        "enable": False,
        "workgroup": "WORKGROUP",
        "loglevel": 1,
        "shares": {"share": [{"uuid": "s1", "enable": True}]},
        "monitor": {"device": ["/dev/sda", "/dev/sdb"]},
    }
    # desired wins wholesale for keys it does model (lists are replaced,
    # not per-element merged) and inputs are never mutated
    assert omv_merge_write(
        {"shares": {"share": [{"uuid": "s1"}]}}, {"shares": {"share": []}}
    ) == {"shares": {"share": []}}
    assert current["enable"] is True


def test_merge_write_preserves_email_password():
    current = {
        "enable": True,
        "authentication": {"enable": True, "username": "apikey", "password": "stored-secret"},
    }
    # Normal converge: desired is password-stripped (vault holds a
    # placeholder), so the stored password is carried through verbatim.
    desired = omv_without(
        {
            "enable": True,
            "authentication": {"enable": True, "username": "apikey", "password": "placeholder"},
        },
        "authentication.password",
    )
    payload = omv_merge_write(current, desired)
    assert payload["authentication"]["password"] == "stored-secret"
    # omv_email_force_rewrite: desired carries the vault password and wins
    forced = {
        "enable": True,
        "authentication": {"enable": True, "username": "apikey", "password": "placeholder"},
    }
    assert omv_merge_write(current, forced)["authentication"]["password"] == "placeholder"


def test_merge_write_edge_cases():
    desired = {"a": 1}
    # non-dict current (nothing to merge) yields the desired state
    assert omv_merge_write(None, desired) == desired
    assert omv_merge_write([], desired) == desired
    assert omv_merge_write({}, desired) == desired
    # deep copies — mutating the payload never touches the inputs
    current = {"n": {"x": [1]}}
    payload = omv_merge_write(current, {"n": {"y": 2}})
    payload["n"]["x"].append(3)
    payload["n"]["y"] = 9
    assert current == {"n": {"x": [1]}}
    assert desired == {"a": 1}


def main():
    for test in (
        test_deep_match,
        test_without,
        test_merge_write_keeps_current_keys,
        test_merge_write_preserves_email_password,
        test_merge_write_edge_cases,
    ):
        test()
    print("omv filter self-check OK")


if __name__ == "__main__":
    main()
