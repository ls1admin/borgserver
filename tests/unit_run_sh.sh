#!/bin/bash
# Unit tests for the pure helpers in data/run.sh. No Docker required.
# Run: bash tests/unit_run_sh.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
# shellcheck source=tests/lib.sh
source "${HERE}/lib.sh"
# shellcheck disable=SC1091
# shellcheck source=data/run.sh
source "${HERE}/../data/run.sh"

TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}" "${PWD}/pwned_marker"' EXIT

ssh-keygen -q -t ed25519 -N '' -f "${TMP}/key_a"
ssh-keygen -q -t ed25519 -N '' -f "${TMP}/key_b"
KEY_A="$(cat "${TMP}/key_a.pub")"
KEY_B="$(cat "${TMP}/key_b.pub")"

echo "== is_valid_client_name =="
assert_ok    "accepts a hostname"            is_valid_client_name "web01.example.com"
assert_ok    "accepts underscores and dashes" is_valid_client_name "host_1-2"
# shellcheck disable=SC2016
assert_fails "rejects command substitution"  is_valid_client_name '$(touch /pwned)'
# shellcheck disable=SC2016
assert_fails "rejects backticks"             is_valid_client_name 'a`id`b'
assert_fails "rejects path traversal"        is_valid_client_name "../etc"
assert_fails "rejects dotdot"                is_valid_client_name ".."
assert_fails "rejects dot"                   is_valid_client_name "."
assert_fails "rejects spaces"                is_valid_client_name "two words"
assert_fails "rejects semicolons"            is_valid_client_name "a;id"
assert_fails "rejects the empty string"      is_valid_client_name ""

echo "== extract_first_key =="
printf '%s\n' "$KEY_A" > "${TMP}/one_key"
assert_eq "$KEY_A" "$(extract_first_key "${TMP}/one_key")" "returns the only key"

printf '\n# a comment\n\n%s\n' "$KEY_A" > "${TMP}/comments"
assert_eq "$KEY_A" "$(extract_first_key "${TMP}/comments")" "skips blanks and comments"

printf '%s\n%s\n' "$KEY_A" "$KEY_B" > "${TMP}/two_keys"
assert_eq "$KEY_A" "$(extract_first_key "${TMP}/two_keys")" "returns only the first of two keys"

printf 'command="/bin/sh" %s\n' "$KEY_A" > "${TMP}/with_options"
assert_fails "rejects a key line carrying its own options" extract_first_key "${TMP}/with_options"

: > "${TMP}/empty"
assert_fails "rejects an empty file" extract_first_key "${TMP}/empty"

printf 'not a key at all\n' > "${TMP}/garbage"
assert_fails "rejects garbage" extract_first_key "${TMP}/garbage"

echo "== is_valid_public_key =="
assert_ok    "accepts a real key"   is_valid_public_key "$KEY_A"
assert_fails "rejects a fake key"   is_valid_public_key "ssh-ed25519 AAAAnotbase64 broken"

echo "== append_only_flag =="
assert_eq "--append-only"            "$(append_only_flag 1.4)" "1.4 uses --append-only"
assert_eq "--permissions=no-delete"  "$(append_only_flag 2.0)" "2.0 uses --permissions=no-delete"

echo "== escape_authorized_keys_value =="
assert_eq 'a\"b'   "$(escape_authorized_keys_value 'a"b')"   "escapes double quotes"
assert_eq 'a\\b'   "$(escape_authorized_keys_value 'a\b')"   "escapes backslashes"

echo "== build_forced_command =="
CMD="$(build_forced_command "/backup/web01" "no" "1.4" "" "/usr/bin/borg")"
assert_contains "$CMD" "cd /backup/web01;"                      "changes into the repo path"
assert_contains "$CMD" "/usr/bin/borg serve"                    "invokes the configured borg binary"
assert_contains "$CMD" "--restrict-to-path /backup/web01"       "restricts to the repo path"
assert_not_contains "$CMD" "--append-only"                      "no append-only unless requested"

CMD="$(build_forced_command "/backup/web01" "yes" "1.4" "" "/usr/bin/borg")"
assert_contains "$CMD" "--append-only"                          "1.4 append-only flag"

CMD="$(build_forced_command "/backup/web01" "yes" "2.0" "" "/usr/bin/borg2")"
assert_contains "$CMD" "/usr/bin/borg2 serve"                   "2.0 uses borg2"
assert_contains "$CMD" "--permissions=no-delete"                "2.0 append-only equivalent"
assert_not_contains "$CMD" "--append-only"                      "2.0 does not use --append-only"

CMD="$(build_forced_command "/backup/web01" "no" "1.4" "--progress --debug" "/usr/bin/borg")"
assert_contains "$CMD" "--progress --debug"                     "passes BORG_SERVE_ARGS through"

echo "== authorized_keys_line =="
LINE="$(authorized_keys_line 'cd /backup/x; borg serve' "$KEY_A")"
assert_contains "$LINE" 'restrict,command="cd /backup/x; borg serve" ' "emits restrict + forced command"
assert_contains "$LINE" "$KEY_A"                                        "appends the key"

echo "== import_client_keys =="
KEYDIR="${TMP}/clients"
DATADIR="${TMP}/backup"
AKP="${TMP}/authorized_keys"
mkdir -p "$KEYDIR" "$DATADIR"

printf '%s\n' "$KEY_A" > "${KEYDIR}/web01"
printf '%s\n%s\n' "$KEY_B" "$KEY_A" > "${KEYDIR}/twokeys"
# A filename that IS a command substitution, with no slashes so the redirect
# above can actually create it on disk (a real filename cannot contain '/').
# The single-quoted literal keeps the test shell from expanding it.
# shellcheck disable=SC2016
printf '%s\n' "$KEY_A" > "${KEYDIR}/"'$(touch pwned_marker)'
printf '%s\n' "$KEY_A" > "${KEYDIR}/.hidden"
printf 'ssh-ed25519 AAAAnotarealkey nope\n' > "${KEYDIR}/malformed"
# shellcheck disable=SC2016
assert_ok "the hostile filename literally exists on disk" \
	test -e "${KEYDIR}/"'$(touch pwned_marker)'

# Set the globals import_client_keys reads on their own lines: assignments
# prefixed to a *function* call are not reliably scoped to that call in bash.
BORG_ADMIN=""
BORG_APPEND_ONLY="no"
BORG_SERIES="1.4"
BORG_BIN="/usr/bin/borg"
BORG_SERVE_ARGS=""
import_client_keys "$KEYDIR" "$DATADIR" "$AKP" > "${TMP}/import.log" 2>&1
assert_eq "0" "$?" "import succeeds when at least one key is usable"

AK="$(cat "$AKP")"
# An injected `touch pwned_marker` would run relative to the test process's cwd
# (not $KEYDIR, not $TMP) if the filename were ever passed through a shell.
assert_file_missing "${PWD}/pwned_marker" "a filename containing \$(...) is not executed as a command"
assert_eq "2" "$(grep -c 'restrict,command=' "$AKP")" "only the two well-formed clients are imported"

# authorized_keys(5): the command= value is executed by the connecting user's
# shell at login time, not by import_client_keys itself. Replaying every
# generated forced command through a real shell -- exactly what sshd does --
# is what would actually catch a hostile client name that slipped past
# validation and got embedded, unescaped, in a forced command.
while IFS= read -r ak_line ; do
	ak_cmd="${ak_line#restrict,command=\"}"
	ak_cmd="${ak_cmd%%\" *}"
	bash -c "$ak_cmd" >/dev/null 2>&1 || true
done < "$AKP"
assert_file_missing "${PWD}/pwned_marker" "no generated forced command executes an attacker-controlled substitution when run as sshd would run it"
assert_contains "$AK" "--restrict-to-path ${DATADIR}/web01" "web01 is restricted to its own repo"
assert_contains "$AK" "--restrict-to-path ${DATADIR}/twokeys" "twokeys is restricted to its own repo"
assert_eq "1" "$(grep -cF "$KEY_B" "$AKP")" "only the first key of a two-key file is used"
assert_not_contains "$AK" "hidden" "hidden files are ignored"
assert_not_contains "$AK" "malformed" "a malformed key file is skipped"
assert_ok "creates the repo directory" test -d "${DATADIR}/web01"
assert_eq "600" "$(stat -c '%a' "$AKP")" "authorized_keys is mode 0600"

echo "== import_client_keys: admin and append-only =="
AKP2="${TMP}/authorized_keys2"
BORG_ADMIN="web01"
BORG_APPEND_ONLY="yes"
import_client_keys "$KEYDIR" "$DATADIR" "$AKP2" >/dev/null 2>&1
ADMIN_LINE="$(grep -F "$KEY_A" "$AKP2")"
OTHER_LINE="$(grep -F "$KEY_B" "$AKP2")"
# The admin's path is the data dir itself, so the forced command ends there and
# the closing quote of the command= option follows immediately.
assert_contains "$ADMIN_LINE" "--restrict-to-path ${DATADIR}\"" "the admin is restricted to the whole data dir"
assert_not_contains "$ADMIN_LINE" "--append-only" "the admin is never append-only"
assert_contains "$OTHER_LINE" "--append-only" "non-admin clients get --append-only"

AKP3="${TMP}/authorized_keys3"
BORG_ADMIN=""
BORG_APPEND_ONLY="yes"
BORG_SERIES="2.0"
BORG_BIN="/usr/bin/borg2"
import_client_keys "$KEYDIR" "$DATADIR" "$AKP3" >/dev/null 2>&1
assert_contains "$(cat "$AKP3")" "--permissions=no-delete" "the 2.0 series uses the permissions flag"
BORG_SERIES="1.4"
BORG_BIN="/usr/bin/borg"
BORG_APPEND_ONLY="no"

echo "== import_client_keys: nothing usable =="
EMPTYDIR="${TMP}/empty_clients"
mkdir -p "$EMPTYDIR"
assert_fails "returns non-zero when no key is usable" \
	import_client_keys "$EMPTYDIR" "$DATADIR" "${TMP}/authorized_keys4"

echo "== sync_ownership =="
BORG_CHOWN="bogus"
assert_fails "rejects an invalid BORG_CHOWN value" sync_ownership "$DATADIR"
BORG_CHOWN="never"
assert_ok "never is a no-op" sync_ownership "$DATADIR"
BORG_CHOWN="auto"

finish
