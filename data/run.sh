#!/bin/bash
# Start script for docker-borgserver.
#
# The file is safe to source: it only defines functions and defaults at file
# scope, and main() runs only when the script is executed directly. tests/
# depends on that.

BORG_DATA_DIR="${BORG_DATA_DIR:-/backup}"
SSH_KEY_DIR="${SSH_KEY_DIR:-/sshkeys}"
AUTHORIZED_KEYS_PATH="${AUTHORIZED_KEYS_PATH:-/home/borg/.ssh/authorized_keys}"
BORG_BIN="${BORG_BIN:-/usr/bin/borg}"
BORG_SERIES="${BORG_SERIES:-1.4}"
BORG_SERVE_ARGS="${BORG_SERVE_ARGS:-}"
BORG_APPEND_ONLY="${BORG_APPEND_ONLY:-no}"
BORG_ADMIN="${BORG_ADMIN:-}"
BORG_CHOWN="${BORG_CHOWN:-auto}"
PUID="${PUID:-1000}"
PGID="${PGID:-1000}"

# A client key filename becomes a directory name and part of a forced command,
# so it is restricted to a charset with no shell or path meaning.
VALID_CLIENT_NAME_RE='^[A-Za-z0-9._-]+$'

KNOWN_KEY_TYPES='ssh-ed25519 ssh-rsa ecdsa-sha2-nistp256 ecdsa-sha2-nistp384 ecdsa-sha2-nistp521 sk-ssh-ed25519@openssh.com sk-ecdsa-sha2-nistp256@openssh.com'

is_valid_client_name() {
	local name="${1-}"
	[[ "$name" == "." || "$name" == ".." ]] && return 1
	[[ "$name" =~ $VALID_CLIENT_NAME_RE ]]
}

is_known_key_type() {
	local type="${1-}" known
	for known in $KNOWN_KEY_TYPES ; do
		[[ "$type" == "$known" ]] && return 0
	done
	return 1
}

# Print the single public key a client key file is allowed to contribute.
# The first meaningful line must be a bare public key: a line carrying its own
# authorized_keys options would override the forced command we prepend, and any
# further line would become a second, unrestricted entry.
extract_first_key() {
	local keyfile="${1-}" line type
	while IFS= read -r line || [[ -n "$line" ]] ; do
		line="${line#"${line%%[![:space:]]*}"}"
		line="${line%"${line##*[![:space:]]}"}"
		[[ -z "$line" || "$line" == '#'* ]] && continue
		type="${line%%[[:space:]]*}"
		is_known_key_type "$type" || return 1
		printf '%s\n' "$line"
		return 0
	done < "$keyfile"
	return 1
}

is_valid_public_key() {
	local line="${1-}" tmp rc
	tmp="$(mktemp)" || return 1
	printf '%s\n' "$line" > "$tmp"
	ssh-keygen -lf "$tmp" >/dev/null 2>&1
	rc=$?
	rm -f "$tmp"
	return $rc
}

# The 2.x series dropped --append-only in favour of the permissions system.
append_only_flag() {
	case "${1-}" in
		2.*) printf -- '--permissions=no-delete' ;;
		*)   printf -- '--append-only' ;;
	esac
}

escape_authorized_keys_value() {
	local value="${1-}"
	value="${value//\\/\\\\}"
	value="${value//\"/\\\"}"
	printf '%s' "$value"
}

# build_forced_command <repo_path> <append_only> <series> <serve_args> <borg_bin>
build_forced_command() {
	local repo_path="${1-}" append_only="${2-}" series="${3-}" serve_args="${4-}" borg_bin="${5-}"
	local cmd
	printf -v cmd 'cd %s; %s serve --restrict-to-path %s' "$repo_path" "$borg_bin" "$repo_path"
	if [[ -n "$serve_args" ]] ; then
		cmd+=" ${serve_args}"
	fi
	if [[ "$append_only" == "yes" ]] ; then
		cmd+=" $(append_only_flag "$series")"
	fi
	printf '%s' "$cmd"
}

authorized_keys_line() {
	printf 'restrict,command="%s" %s\n' "$(escape_authorized_keys_value "${1-}")" "${2-}"
}

chown_borg() {
	[[ $EUID -eq 0 ]] || return 0
	chown "$(id -u borg):$(id -g borg)" "$@"
}

# import_client_keys <key_dir> <data_dir> <authorized_keys_path>
# Returns 1 if no usable client key was found.
import_client_keys() {
	local key_dir="$1" data_dir="$2" akp="$3"
	local keyfile client_name repo_path key_line forced_cmd append_only imported=0

	: > "$akp"
	chmod 0600 "$akp"

	while IFS= read -r -d '' keyfile ; do
		client_name="$(basename -- "$keyfile")"

		if ! is_valid_client_name "$client_name" ; then
			echo "  !! Skipping '${client_name}': name must match ${VALID_CLIENT_NAME_RE}"
			continue
		fi

		if ! key_line="$(extract_first_key "$keyfile")" ; then
			echo "  !! Skipping '${client_name}': no bare public key on the first non-comment line"
			continue
		fi

		if ! is_valid_public_key "$key_line" ; then
			echo "  !! Skipping '${client_name}': ssh-keygen does not accept its public key"
			continue
		fi

		if [[ -n "$BORG_ADMIN" && "$client_name" == "$BORG_ADMIN" ]] ; then
			repo_path="$data_dir"
			append_only="no"
			echo "  ** Adding client ${client_name} as BORG_ADMIN with full access to ${repo_path}"
		else
			repo_path="${data_dir}/${client_name}"
			append_only="$BORG_APPEND_ONLY"
			echo "  ** Adding client ${client_name} with repo path ${repo_path}"
		fi

		if [[ ! -d "$repo_path" ]] ; then
			mkdir -p "$repo_path"
			chown_borg "$repo_path"
		fi

		forced_cmd="$(build_forced_command "$repo_path" "$append_only" "$BORG_SERIES" "$BORG_SERVE_ARGS" "$BORG_BIN")"
		authorized_keys_line "$forced_cmd" "$key_line" >> "$akp"
		imported=$((imported + 1))
	done < <(find "$key_dir" ! -regex '.*/\..*' -a -type f -print0 | sort -z)

	[[ $imported -gt 0 ]]
}

generate_host_keys() {
	local key_dir="$1" keytype
	mkdir -p "${key_dir}/host"
	for keytype in ed25519 rsa ; do
		if [[ ! -f "${key_dir}/host/ssh_host_${keytype}_key" ]] ; then
			echo "  ** Creating SSH Hostkey [${keytype}]..."
			ssh-keygen -q -f "${key_dir}/host/ssh_host_${keytype}_key" -N '' -t "$keytype"
		fi
	done
}

# Recursively chowning the data dir on every start is O(repository size); with
# the default policy it only happens when the top-level ownership is actually
# wrong, e.g. on first start or after a PUID/PGID change. New client
# directories are chowned as they are created, in import_client_keys.
sync_ownership() {
	local data_dir="$1" uid gid
	case "$BORG_CHOWN" in
		never|always|auto) ;;
		*)
			echo "ERROR: BORG_CHOWN must be one of auto|always|never (got '${BORG_CHOWN}')" >&2
			return 1
			;;
	esac
	[[ $EUID -eq 0 ]] || return 0
	uid="$(id -u borg)"
	gid="$(id -g borg)"
	case "$BORG_CHOWN" in
		never)
			return 0
			;;
		always)
			echo " * BORG_CHOWN=always: chowning ${data_dir} recursively..."
			chown -R "${uid}:${gid}" "$data_dir"
			;;
		auto)
			if [[ "$(stat -c '%u:%g' "$data_dir")" != "${uid}:${gid}" ]] ; then
				echo " * ${data_dir} is not owned by borg (${uid}:${gid}), running a one-time recursive chown..."
				chown -R "${uid}:${gid}" "$data_dir"
			fi
			;;
	esac
}

main() {
	set -euo pipefail
	local dir error

	usermod -o -u "$PUID" borg &>/dev/null || true
	groupmod -o -g "$PGID" borg &>/dev/null || true

	# shellcheck disable=SC1091
	source /etc/os-release
	echo "########################################################"
	echo -n " * Docker BorgServer powered by "
	"$BORG_BIN" -V
	echo " * Based on ${PRETTY_NAME}"
	echo "########################################################"
	echo " * User  id: $(id -u borg)"
	echo " * Group id: $(id -g borg)"
	echo "########################################################"

	if [[ "$BORG_APPEND_ONLY" == "yes" && -z "$BORG_ADMIN" ]] ; then
		echo "WARNING: BORG_APPEND_ONLY is active, but no BORG_ADMIN was specified!"
	fi

	for dir in "$BORG_DATA_DIR" "$SSH_KEY_DIR" "${SSH_KEY_DIR}/clients" ; do
		echo " * Testing directory: ${dir}"
		if [[ ! -d "$dir" ]] ; then
			echo "ERROR: ${dir} is no directory!" >&2
			exit 1
		fi
	done

	echo " * Checking / Preparing SSH Host-Keys..."
	generate_host_keys "$SSH_KEY_DIR"

	echo "########################################################"
	echo " * Starting SSH-Key import..."
	if ! import_client_keys "${SSH_KEY_DIR}/clients" "$BORG_DATA_DIR" "$AUTHORIZED_KEYS_PATH" ; then
		echo "ERROR: No usable SSH pubkey file found in ${SSH_KEY_DIR}/clients" >&2
		exit 1
	fi

	echo " * Validating structure of generated ${AUTHORIZED_KEYS_PATH}..."
	if ! error="$(ssh-keygen -lf "$AUTHORIZED_KEYS_PATH" 2>&1 >/dev/null)" ; then
		echo "ERROR: ${error}" >&2
		exit 1
	fi

	chown_borg "$AUTHORIZED_KEYS_PATH"
	chmod 0600 "$AUTHORIZED_KEYS_PATH"
	sync_ownership "$BORG_DATA_DIR"

	echo "########################################################"
	echo " * Init done! Starting SSH-Daemon..."
	# exec so sshd becomes PID 1 and receives SIGTERM from `docker stop`;
	# without it, in-flight backups are killed by the post-timeout SIGKILL.
	exec /usr/sbin/sshd -D -e
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]] ; then
	main "$@"
fi
