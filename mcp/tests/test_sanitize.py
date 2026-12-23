"""Untrusted output: escapes, control characters, truncation."""

from __future__ import annotations

import json

from hostpilot_mcp.sanitize import Budget, clean, clean_data, truncate_data, truncate_tail


def test_clean_strips_escapes_and_controls() -> None:
    raw = "\x1b[31mred\x1b[0m \x1b]8;;http://x\x07link\x1b]8;;\x07 a\x00b\x07c\x7f d\u200be\u202ef\ufeff"
    assert clean(raw) == "red link abc def"


def test_clean_keeps_newlines_and_tabs() -> None:
    assert clean("a\tb\r\nc\rd\n") == "a\tb\nc\nd\n"


def test_clean_data_recurses() -> None:
    data = {"k\x1b[1m": ["\x1b[2Jx", {"y": "z\x08"}], "n": 3, "b": None}
    assert clean_data(data) == {"k": ["x", {"y": "z"}], "n": 3, "b": None}


def test_truncate_tail() -> None:
    text = "".join(f"line {i}\n" for i in range(1000))
    out, dropped = truncate_tail(text, 500)
    assert len(out) <= 500 and dropped == len(text) - 500
    assert out.startswith("[... ") and out.endswith("line 999\n")
    assert truncate_tail("short", 500) == ("short", 0)


def test_truncate_data_lists_keep_newest_entries() -> None:
    data = {"source": "journal", "entries": [{"message": f"m{i}" * 10} for i in range(500)]}
    out, dropped = truncate_data(data, 1000)
    assert len(json.dumps(out)) <= 1100 and dropped > 0
    assert out["entries"][-1] == data["entries"][-1]
    assert out["source"] == "journal"


def test_truncate_data_other_lists_keep_first() -> None:
    out, _ = truncate_data({"packages": [f"pkg{i}" for i in range(1000)]}, 200)
    assert out["packages"][0] == "pkg0"


def test_truncate_data_small_is_untouched() -> None:
    data = {"a": 1}
    assert truncate_data(data, 100) == (data, 0)


def test_budget() -> None:
    assert Budget(20000, 4).per_part == 5000
    assert Budget(20000, 1000).per_part == 400
    assert Budget(20000, 0).per_part == 20000
