#!/usr/bin/env python3
"""Self-check for the omv role's filter plugin: python3 tests/test_omv_filters.py."""

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "filter_plugins"))

from omv_filters import omv_deep_match, omv_without  # noqa: E402


def main():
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

    print("omv filter self-check OK")


if __name__ == "__main__":
    main()
