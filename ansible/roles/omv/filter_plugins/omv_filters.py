"""Filters for the `omv` role: deep-subset compare and nested-key removal.

Loaded from roles/omv/filter_plugins/ (added to the plugin path when the
role loads). Self-check: python3 roles/omv/tests/test_omv_filters.py
"""

import copy


def omv_deep_match(desired, current):
    """True when every key of `desired` exists in `current` and is deeply equal.

    Subset semantics: extra keys in `current` are ignored, so reads that embed
    child models (conf.service.smb nests its shares) compare clean against
    singleton desired state. Missing keys/objects count as differing, which is
    what triggers a write. Lists match order-insensitively.
    """
    if isinstance(desired, dict):
        return isinstance(current, dict) and all(
            key in current and omv_deep_match(value, current[key])
            for key, value in desired.items()
        )
    if isinstance(desired, list):
        if not isinstance(current, list) or len(current) != len(desired):
            return False
        remaining = list(current)
        for want in desired:
            for index, have in enumerate(remaining):
                if omv_deep_match(want, have):
                    del remaining[index]
                    break
            else:
                return False
        return True
    # bools only equal bools (Python's True == 1 must not read as in sync)
    return desired == current and isinstance(desired, bool) == isinstance(current, bool)


def omv_without(data, dotted_path):
    """Deep copy of `data` with the nested key at `dotted_path` removed.

    Used for conf.system.notification.email's authentication.password (the
    vault holds a placeholder, the DB the real value) and for uuids on
    iterable objects (OMV assigns the real uuid on create). A missing path is
    a no-op. Never mutates the input.
    """
    out = copy.deepcopy(data)
    node = out
    for key in dotted_path.split(".")[:-1]:
        if not isinstance(node, dict) or key not in node:
            return out
        node = node[key]
    if isinstance(node, dict):
        node.pop(dotted_path.split(".")[-1], None)
    return out


def omv_merge_write(current, desired):
    """Deep copy of `current` with `desired` merged over it (desired wins).

    Singleton Config.set writes build the DB element from the payload alone,
    so the write payload is the freshly read current object with the desired
    state merged over it: keys the desired state does not model — smb/nfs
    `shares` children, smartmontools monitor devices, the stored email
    password — survive the write instead of being reset. Equivalent to
    `combine(..., recursive=True)`, as a filter so the write payload is
    testable (tests/test_omv_filters.py). Non-dict `current` (nothing to
    preserve) yields a deep copy of `desired`. Never mutates the input.
    """
    if not isinstance(current, dict) or not isinstance(desired, dict):
        return copy.deepcopy(desired)
    out = copy.deepcopy(current)
    for key, value in desired.items():
        if isinstance(value, dict) and isinstance(out.get(key), dict):
            out[key] = omv_merge_write(out[key], value)
        else:
            out[key] = copy.deepcopy(value)
    return out


class FilterModule(object):
    """omv role filters."""

    # pylint: disable=too-few-public-methods
    def filters(self):
        return {
            "omv_deep_match": omv_deep_match,
            "omv_without": omv_without,
            "omv_merge_write": omv_merge_write,
        }
