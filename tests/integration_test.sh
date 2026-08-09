#!/bin/bash
# End-to-end smoke test: start the built image, drive a version-matched borg
# client against it over ssh, and assert the hardening behaviours.
#
# Run: IMAGE=borgserver:test-1.4 BORG_PACKAGE=borgbackup BORG_SERIES=1.4 \
#      bash tests/integration_test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
# shellcheck source=tests/lib.sh
source "${HERE}/lib.sh"

IMAGE="${IMAGE:-borgserver:test}"
BORG_PACKAGE="${BORG_PACKAGE:-borgbackup}"
BORG_SERIES="${BORG_SERIES:-1.4}"
BASE_IMAGE="${BASE_IMAGE:-debian:trixie-slim}"

SUFFIX="$$"
NET="borgtest-net-${SUFFIX}"
SRV="borgtest-srv-${SUFFIX}"
SRV_AO="borgtest-srv-ao-${SUFFIX}"
WORK="$(mktemp -d)"
chmod 0755 "$WORK"

cleanup() {
	docker rm -f "$SRV" "$SRV_AO" >/dev/null 2>&1
	docker network rm "$NET" >/dev/null 2>&1
	docker run --rm -v "${WORK}:/work" --entrypoint chown "$IMAGE" \
		-R "$(id -u):$(id -g)" /work >/dev/null 2>&1 || true
	rm -rf "$WORK"
}
trap cleanup EXIT

echo "== fixture =="
mkdir -p "${WORK}/sshkeys/clients" "${WORK}/backup"
ssh-keygen -q -t ed25519 -N '' -f "${WORK}/client_key"
ssh-keygen -q -t ed25519 -N '' -f "${WORK}/other_key"
cp "${WORK}/client_key.pub" "${WORK}/sshkeys/clients/testclient"
# A filename that would be executed by a shell if the name were interpolated
# into a command: the container must skip it, not run it. The name must
# contain no slash, or `cp` fails and the test proves nothing. run.sh runs
# with cwd `/` in the container, so an injected touch lands at /pwned_marker.
cp "${WORK}/client_key.pub" "${WORK}/sshkeys/clients/\$(touch pwned_marker)"
# A file with a second key must contribute at most one restricted entry.
cat "${WORK}/other_key.pub" "${WORK}/client_key.pub" > "${WORK}/sshkeys/clients/twokeys"

docker network create "$NET" >/dev/null
docker run -d --name "$SRV" --network "$NET" \
	-v "${WORK}/sshkeys:/sshkeys" -v "${WORK}/backup:/backup" "$IMAGE" >/dev/null

echo "== startup =="
ready=1
for _ in $(seq 1 60) ; do
	if docker exec "$SRV" bash -c 'exec 3<>/dev/tcp/127.0.0.1/22' >/dev/null 2>&1 ; then
		ready=0
		break
	fi
	sleep 1
done
if [[ $ready -ne 0 ]] ; then
	echo "server did not come up; logs:"
	docker logs "$SRV"
fi
assert_eq "0" "$ready" "sshd accepts connections"

assert_ok "sshd validates its own config" \
	docker exec "$SRV" /usr/sbin/sshd -t

assert_eq '*' "$(docker exec "$SRV" sh -c 'getent shadow borg | cut -d: -f2')" \
	"the borg account is not locked (sshd rejects '!'-prefixed shadow entries when UsePAM is off)"

assert_ok "the hostile client filename was not executed" \
	docker exec "$SRV" test ! -e /pwned_marker

AK="$(docker exec "$SRV" cat /home/borg/.ssh/authorized_keys)"
assert_eq "2" "$(printf '%s\n' "$AK" | grep -c 'restrict,command=')" \
	"exactly two clients imported (hostile filename skipped)"
assert_eq "0" "$(printf '%s\n' "$AK" | grep -cv 'restrict,command=')" \
	"every authorized_keys line carries a forced command"
assert_contains "$AK" "--restrict-to-path /backup/testclient" "testclient is path-restricted"

echo "== borg round trip =="
if [[ "$BORG_SERIES" == 2.* ]] ; then
	BORG_CLIENT_SCRIPT='borg2 repo-create --encryption=none && borg2 create smoke /etc/hostname && borg2 repo-list'
	# borg 2.x reads a single-slash path as relative to the forced command's
	# cwd; a double slash is what means "absolute" there. borg 1.x treats a
	# single slash as absolute already.
	BORG_REPO_URL="ssh://borg@${SRV}//backup/testclient/smokerepo"
else
	BORG_CLIENT_SCRIPT='borg init -e none && borg create ::smoke /etc/hostname && borg list'
	BORG_REPO_URL="ssh://borg@${SRV}/backup/testclient/smokerepo"
fi

CLIENT_OUT="$(docker run --rm --network "$NET" -v "${WORK}:/work" \
	-e DEBIAN_FRONTEND=noninteractive \
	-e BORG_REPO="${BORG_REPO_URL}" \
	-e BORG_RSH="ssh -i /work/client_key -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null" \
	-e BORG_UNKNOWN_UNENCRYPTED_REPO_ACCESS_IS_OK=yes \
	-e BORG_RELOCATED_REPO_ACCESS_IS_OK=yes \
	"$BASE_IMAGE" bash -c "
		apt-get update -qq >/dev/null 2>&1 &&
		apt-get install -y -qq --no-install-recommends ${BORG_PACKAGE} openssh-client >/dev/null 2>&1 &&
		chmod 600 /work/client_key &&
		${BORG_CLIENT_SCRIPT}" 2>&1)"
CLIENT_RC=$?
if [[ $CLIENT_RC -ne 0 ]] ; then
	echo "client output:"
	printf '%s\n' "$CLIENT_OUT"
fi
assert_eq "0" "$CLIENT_RC" "borg init + create + list round trip succeeds"
assert_contains "$CLIENT_OUT" "smoke" "the created archive is listed"
assert_ok "the repository landed in the client's own directory" \
	test -d "${WORK}/backup/testclient/smokerepo"

echo "== append-only mapping =="
docker run -d --name "$SRV_AO" --network "$NET" \
	-e BORG_APPEND_ONLY=yes -e BORG_ADMIN=testclient \
	-v "${WORK}/sshkeys:/sshkeys" -v "${WORK}/backup:/backup" "$IMAGE" >/dev/null
ready_ao=1
for _ in $(seq 1 60) ; do
	if docker exec "$SRV_AO" bash -c 'exec 3<>/dev/tcp/127.0.0.1/22' >/dev/null 2>&1 ; then
		ready_ao=0
		break
	fi
	sleep 1
done
if [[ $ready_ao -ne 0 ]] ; then
	echo "append-only server did not come up; logs:"
	docker logs "$SRV_AO"
fi
assert_eq "0" "$ready_ao" "append-only sshd accepts connections"

AK_AO="$(docker exec "$SRV_AO" cat /home/borg/.ssh/authorized_keys)"
if [[ "$BORG_SERIES" == 2.* ]] ; then
	assert_contains "$AK_AO" "--permissions=no-delete" "2.x maps append-only to --permissions=no-delete"
	assert_not_contains "$AK_AO" "--append-only" "2.x never emits --append-only"
else
	assert_contains "$AK_AO" "--append-only" "1.x emits --append-only"
fi
ADMIN_AK="$(printf '%s\n' "$AK_AO" | grep -F "$(awk '{print $2}' "${WORK}/client_key.pub")")"
assert_not_contains "$ADMIN_AK" "no-delete" "the BORG_ADMIN key is not restricted (no-delete)"
assert_not_contains "$ADMIN_AK" "--append-only" "the BORG_ADMIN key is not restricted (append-only)"

echo "== signal handling =="
START="$(date +%s)"
docker stop --time 30 "$SRV" >/dev/null
ELAPSED=$(( $(date +%s) - START ))
if [[ $ELAPSED -lt 10 ]] ; then
	_pass "docker stop terminates promptly via SIGTERM (${ELAPSED}s)"
else
	_fail "docker stop terminates promptly via SIGTERM" \
		"took ${ELAPSED}s, so sshd is not PID 1 and the container was SIGKILLed"
fi

finish
