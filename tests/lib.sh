#!/bin/bash
# Minimal assertion helpers for the borgserver shell tests.
# Sourced by tests/unit_run_sh.sh and tests/integration_test.sh.

TESTS_RUN=0
TESTS_FAILED=0

_pass() {
	TESTS_RUN=$((TESTS_RUN + 1))
	printf '  ok   %s\n' "$1"
}

_fail() {
	TESTS_RUN=$((TESTS_RUN + 1))
	TESTS_FAILED=$((TESTS_FAILED + 1))
	printf '  FAIL %s\n' "$1"
	shift
	local detail
	for detail in "$@" ; do
		printf '       %s\n' "$detail"
	done
}

# assert_eq <expected> <actual> <message>
assert_eq() {
	if [[ "$1" == "$2" ]] ; then
		_pass "$3"
	else
		_fail "$3" "expected: $1" "actual:   $2"
	fi
}

# assert_contains <haystack> <needle> <message>
assert_contains() {
	if [[ "$1" == *"$2"* ]] ; then
		_pass "$3"
	else
		_fail "$3" "expected to contain: $2" "actual: $1"
	fi
}

# assert_not_contains <haystack> <needle> <message>
assert_not_contains() {
	if [[ "$1" != *"$2"* ]] ; then
		_pass "$3"
	else
		_fail "$3" "expected NOT to contain: $2" "actual: $1"
	fi
}

# assert_ok <message> <command...>
assert_ok() {
	local message="$1"
	shift
	if "$@" >/dev/null 2>&1 ; then
		_pass "$message"
	else
		_fail "$message" "command failed: $*"
	fi
}

# assert_fails <message> <command...>
assert_fails() {
	local message="$1"
	shift
	if "$@" >/dev/null 2>&1 ; then
		_fail "$message" "command unexpectedly succeeded: $*"
	else
		_pass "$message"
	fi
}

# assert_file_missing <path> <message>
assert_file_missing() {
	if [[ ! -e "$1" ]] ; then
		_pass "$2"
	else
		_fail "$2" "file exists but should not: $1"
	fi
}

finish() {
	printf '\n%d checks, %d failed\n' "$TESTS_RUN" "$TESTS_FAILED"
	[[ $TESTS_FAILED -eq 0 ]]
}
