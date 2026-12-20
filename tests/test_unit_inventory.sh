#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2119  # literal $ in remote commands; make_fixture takes optional args
# Unit tests: inventory parsing, validation, hosts add/remove. No network.
# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

test_list_parses_comments_whitespace_and_legacy_format() {
    require_core
    local d
    d="$(make_fixture "# a full-line comment mentioning hidden-host
   
	web01   |  192.0.2.10  |  linux  | admin | 2222 | web,prod
db01|192.0.2.20|linux
  win01 | 192.0.2.30 | windows |  |  | ad
# legacy-commented|192.0.2.99|linux")"
    use_config "$d"
    hp hosts list
    assert_rc 0
    assert_contains "$OUT" "web01"
    assert_contains "$OUT" "192.0.2.10"
    assert_contains "$OUT" "db01"
    assert_contains "$OUT" "192.0.2.20"
    assert_contains "$OUT" "win01"
    assert_contains "$OUT" "windows"
    assert_contains "$OUT" "2222" "per-host port should be listed"
    assert_contains "$OUT" "admin" "per-host user should be listed"
    assert_not_contains "$OUT" "hidden-host" "comment text shown as a host"
    assert_not_contains "$OUT" "legacy-commented" "commented host shown"
    hp hosts check
    assert_rc 0 "valid inventory (incl. legacy 3-field line) must pass hosts check"
}

test_legacy_original_hosts_conf() {
    require_core
    # Verbatim format of the original project's hosts.conf.
    use_config "$(make_fixture 'linux1|192.168.56.10|linux
linux2|192.168.56.20|linux
windows1|192.168.56.30|windows
windows2|192.168.56.40|windows')"
    hp hosts check
    assert_rc 0
    hp hosts list
    assert_rc 0
    local n
    for n in linux1 linux2 windows1 windows2; do assert_contains "$OUT" "$n"; done
}

test_check_reports_bad_os_with_line_number() {
    require_core
    use_config "$(make_fixture '# header
good1 | 192.0.2.1 | linux

bad1  | 192.0.2.2 | solaris')"
    hp hosts check
    assert_rc_not 0 "bad os must fail validation"
    assert_contains "$OUT" "solaris"
    assert_match "$OUT" '([Ll]ine[^0-9]{0,3}4([^0-9]|$))|(:4:)' "error should point at line 4"
}

test_check_reports_duplicate_names() {
    require_core
    use_config "$(make_fixture 'dup | 192.0.2.1 | linux
other | 192.0.2.2 | linux
dup | 192.0.2.3 | linux')"
    hp hosts check
    assert_rc_not 0 "duplicate names must fail validation"
    assert_contains "$OUT" "dup"
    assert_match "$OUT" '([Ll]ine[^0-9]{0,3}3([^0-9]|$))|(:3:)' "error should point at line 3"
}

test_check_reports_missing_address_and_bad_port() {
    require_core
    use_config "$(make_fixture 'noaddr |  | linux
badport | 192.0.2.5 | linux | root | notaport')"
    hp hosts check
    assert_rc_not 0
    assert_match "$OUT" '([Ll]ine[^0-9]{0,3}1([^0-9]|$))|(:1:)' "missing address on line 1"
    assert_match "$OUT" '([Ll]ine[^0-9]{0,3}2([^0-9]|$))|(:2:)' "bad port on line 2"
}

test_actions_refuse_invalid_inventory() {
    require_core
    use_config "$(make_fixture 'ok | 127.0.0.1 | linux | root | 1
bad | 127.0.0.2 | plan9')"
    hp status
    assert_rc_not 0 "status must not silently ignore an invalid inventory"
    assert_contains "$OUT" "plan9"
}

test_hosts_add_and_remove() {
    require_core
    local d
    d="$(make_fixture)"
    use_config "$d"
    hp hosts add newbox 192.0.2.77 linux --user ops --port 2200 --tags web,new
    assert_rc 0 "hosts add"
    hp hosts list
    assert_contains "$OUT" "newbox"
    assert_contains "$OUT" "192.0.2.77"
    hp hosts check
    assert_rc 0 "inventory still valid after add"
    assert_contains "$(cat "$d/hosts.conf")" "# test inventory" "add must keep existing comments"
    hp run -t tag:new --dry-run -- true
    assert_contains "$OUT" "newbox" "tags given to hosts add should be usable"

    hp hosts add newbox 192.0.2.78 linux
    assert_rc_not 0 "adding a duplicate name must fail"
    hp hosts add weird 192.0.2.79 beos
    assert_rc_not 0 "adding a host with a bad os must fail"
    hp hosts add
    assert_rc 2 "hosts add without arguments is a usage error"

    hp hosts remove newbox --yes
    assert_rc 0 "hosts remove"
    hp hosts list
    assert_not_contains "$OUT" "newbox"
    assert_contains "$OUT" "alpha" "remove must not touch other hosts"
    assert_contains "$(cat "$d/hosts.conf")" "# test inventory" "remove must keep comments"

    hp hosts remove does-not-exist --yes
    assert_rc_not 0 "removing an unknown host must fail"
}

test_hosts_remove_is_exact_match() {
    require_core
    local d
    d="$(make_fixture 'web1 | 192.0.2.1 | linux
web10 | 192.0.2.10 | linux
web100 | 192.0.2.100 | linux')"
    use_config "$d"
    hp hosts remove web1 --yes
    assert_rc 0
    hp hosts list
    assert_contains "$OUT" "web10"
    assert_contains "$OUT" "web100"
    assert_eq 2 "$(grep -c '^web' "$d/hosts.conf")" "exactly one line should be removed"
}

run_tests
