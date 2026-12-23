"""Settings: flags, environment variables and refusal rules."""

from __future__ import annotations

import pytest

from hostpilot_mcp.config import SettingsError, is_loopback, parse_settings
from hostpilot_mcp.server import main


def test_defaults() -> None:
    s = parse_settings([], {})
    assert s.command == "serve" and s.transport == "stdio"
    assert s.targets == "all" and not s.allow_write and not s.allow_run
    assert (s.host, s.port, s.max_output_chars) == ("127.0.0.1", 8765, 20000)
    assert s.effective_write_targets == "all"


def test_env() -> None:
    env = {
        "HOSTPILOT_CONFIG_DIR": "/cfg",
        "HOSTPILOT_MCP_TARGETS": "tag:prod",
        "HOSTPILOT_MCP_ALLOW_WRITE": "1",
        "HOSTPILOT_MCP_WRITE_TARGETS": "tag:staging",
        "HOSTPILOT_MCP_ALLOW_RUN": "true",
        "HOSTPILOT_MCP_ALLOW_RESTORE_IN_PLACE": "yes",
        "HOSTPILOT_MCP_TRANSPORT": "streamable-http",
        "HOSTPILOT_MCP_PORT": "9000",
        "HOSTPILOT_MCP_MAX_OUTPUT": "5000",
        "HOSTPILOT_MCP_LOG_LEVEL": "debug",
        "HOSTPILOT_BIN": "/x/hostpilot",
        "HOSTPILOT_MCP_TIMEOUT": "30",
    }
    s = parse_settings([], env)
    assert s.config_dir == "/cfg" and s.targets == "tag:prod"
    assert s.allow_write and s.allow_run and s.allow_restore_in_place
    assert s.effective_write_targets == "tag:staging"
    assert s.transport == "http" and s.port == 9000 and s.max_output_chars == 5000
    assert s.log_level == "DEBUG" and s.hostpilot_bin == "/x/hostpilot" and s.timeout == 30.0


def test_flags_override_env() -> None:
    env = {"HOSTPILOT_MCP_TARGETS": "tag:prod", "HOSTPILOT_MCP_PORT": "9000"}
    s = parse_settings(["--targets", "web01", "--port", "9100", "--allow-write", "--config", "/c"], env)
    assert s.targets == "web01" and s.port == 9100 and s.allow_write and s.config_dir == "/c"


def test_doctor_subcommand() -> None:
    assert parse_settings(["doctor"], {}).command == "doctor"


@pytest.mark.parametrize(
    ("argv", "env", "needle"),
    [
        (["--allow-run-command"], {}, "needs --allow-write"),
        (["--allow-restore-in-place"], {}, "needs --allow-write"),
        (["--transport", "http", "--host", "0.0.0.0"], {}, "without a token"),
        ([], {"HOSTPILOT_MCP_TRANSPORT": "http", "HOSTPILOT_MCP_HOST": "192.168.1.5"}, "without a token"),
        ([], {"HOSTPILOT_MCP_ALLOW_WRITE": "maybe"}, "must be 1/0"),
        ([], {"HOSTPILOT_MCP_PORT": "http"}, "integer"),
        (["--port", "70000"], {}, "--port"),
        (["--max-output-chars", "10"], {}, "at least 1000"),
    ],
)
def test_refused(argv: list[str], env: dict[str, str], needle: str) -> None:
    with pytest.raises(SettingsError, match=needle):
        parse_settings(argv, env)


def test_http_off_loopback_with_token_is_allowed() -> None:
    s = parse_settings(["--transport", "http", "--host", "0.0.0.0"], {"HOSTPILOT_MCP_TOKEN": "s3cret"})
    assert s.auth_token == "s3cret"
    assert "s3cret" not in repr(s)


def test_loopback_detection() -> None:
    assert (
        is_loopback("127.0.0.1")
        and is_loopback("localhost")
        and is_loopback("::1")
        and is_loopback("127.1.2.3")
    )
    assert not is_loopback("0.0.0.0") and not is_loopback("10.0.0.1") and not is_loopback("example.com")


def test_main_refuses_to_start(capsys: pytest.CaptureFixture[str], monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.delenv("HOSTPILOT_MCP_TOKEN", raising=False)
    assert main(["--transport", "http", "--host", "0.0.0.0"]) == 2
    captured = capsys.readouterr()
    assert "without a token" in captured.err and captured.out == ""


def test_version_flag(capsys: pytest.CaptureFixture[str]) -> None:
    with pytest.raises(SystemExit) as exc:
        main(["--version"])
    assert exc.value.code == 0
    assert capsys.readouterr().out.strip() == "hostpilot-mcp 1.2.0"


def test_no_flags_override_env() -> None:
    """m9: BooleanOptionalAction, so a client config can switch an env default off."""
    env = {
        "HOSTPILOT_MCP_ALLOW_WRITE": "1",
        "HOSTPILOT_MCP_ALLOW_RUN": "1",
        "HOSTPILOT_MCP_ALLOW_RESTORE_IN_PLACE": "1",
    }
    s = parse_settings(["--no-allow-run-command", "--no-allow-restore-in-place"], env)
    assert s.allow_write and not s.allow_run and not s.allow_restore_in_place
    s = parse_settings(["--no-allow-write"], {"HOSTPILOT_MCP_ALLOW_WRITE": "1"})
    assert not s.allow_write
    assert parse_settings(["--allow-write"], {"HOSTPILOT_MCP_ALLOW_WRITE": "0"}).allow_write


def test_allowed_hosts() -> None:
    """m5: --allowed-hosts / HOSTPILOT_MCP_ALLOWED_HOSTS."""
    s = parse_settings(["--allowed-hosts", "mcp.lan, 10.0.0.5"], {})
    assert s.allowed_host_list == ["mcp.lan", "10.0.0.5"]
    s = parse_settings([], {"HOSTPILOT_MCP_ALLOWED_HOSTS": "a.lan"})
    assert s.allowed_host_list == ["a.lan"]
    assert parse_settings([], {}).allowed_host_list == []


def test_confirm_dialog_switch() -> None:
    """Review 2, M1: --no-confirm-dialog / HOSTPILOT_MCP_CONFIRM_DIALOG=0 for headless clients."""
    assert parse_settings([], {}).confirm_dialog
    assert not parse_settings([], {"HOSTPILOT_MCP_CONFIRM_DIALOG": "0"}).confirm_dialog
    assert not parse_settings(["--no-confirm-dialog"], {}).confirm_dialog
    assert parse_settings(["--confirm-dialog"], {"HOSTPILOT_MCP_CONFIRM_DIALOG": "0"}).confirm_dialog
    s = parse_settings(["--allow-write", "--no-confirm-dialog"], {})
    summary = s.policy_summary()
    assert summary["confirm_dialog"] is False and "only confirmation" in str(summary["confirmation"])
    assert "rate_limits_per_minute_per_server_process" in summary
