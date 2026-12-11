#!/usr/bin/env bash
# Runs chart/files/offsite-backup.sh in the chart's pinned rclone image, with
# the "s3" remote swapped for rclone's local backend, and a real Pushgateway
# on a throwaway docker network. Needs docker and yq.
set -euo pipefail

repo=$(cd "$(dirname "$0")/../.." && pwd)
script="$repo/chart/files/offsite-backup.sh"
image="$(yq '.offsiteBackup.image.repository' "$repo/chart/values.yaml"):$(yq '.offsiteBackup.image.tag' "$repo/chart/values.yaml")"
pushgateway_image=prom/pushgateway:v1.11.4

[ -f "$script" ] || { echo "missing $script" >&2; exit 1; }

work=$(mktemp -d)
chmod a+rx "$work"
net="offsite-smoke-$$"
pgw="$net-pgw"
cleanup() {
	docker rm -f "$net-terminated" "$pgw" >/dev/null 2>&1 || true
	docker network rm "$net" >/dev/null 2>&1 || true
	docker run --rm -v "$work:/w" --entrypoint /bin/sh "$image" -c 'rm -rf /w/*' >/dev/null 2>&1 || true
	rm -rf "$work" || true
}
trap cleanup EXIT
failures=0
status=0

fail() {
	printf 'FAIL [%s] %s\n' "$1" "$2" >&2
	failures=$((failures + 1))
}

make_old() { touch -t 202001010000 "$@"; }

# new_case NAME: fresh $src and $dest (dest holds bucket "bucket", prefix "unifi").
new_case() {
	src="$work/$1/src"
	dest="$work/$1/dest"
	mkdir -p "$src" "$dest/bucket/unifi"
	chmod -R a+rwX "$work/$1"
}

# script_args [docker args...]: sets $args for running the script on $src and $dest.
# The container runs as 65534: open up $src, and hand $dest to 65534 (rclone's
# local backend sets directory times, which only the owner may do).
script_args() {
	chmod -R a+rwX "$src"
	if [ -n "${LOSTFOUND_PRIVATE:-}" ]; then
		docker run --rm --user 0 -v "$src:/s" --entrypoint /bin/sh "$image" -c 'chown 0:0 /s/lost+found && chmod 700 /s/lost+found'
	fi
	docker run --rm --user 0 -v "$dest:/d" --entrypoint chown "$image" -R 65534:65534 /d
	args=(--network "$net" --user 65534:65534 --read-only --tmpfs /tmp
		-v "$script:/scripts/offsite-backup.sh:ro"
		-v "$src:/backup-src:ro" -v "$dest:/dest" -w /dest
		-e HOME=/tmp -e RCLONE_CONFIG=/dev/null
		-e RCLONE_CONFIG_S3_TYPE=local
		-e OFFSITE_REMOTE=s3:bucket/unifi
		"$@" --entrypoint /bin/sh "$image" /scripts/offsite-backup.sh)
}

# run_script NAME [docker args...]: sets $status, log in $work/NAME.log.
run_script() {
	local name=$1
	shift
	script_args "$@"
	set +e
	docker run --rm "${args[@]}" >"$work/$name.log" 2>&1
	status=$?
	set -e
}

scrape() {
	docker run --rm --network "$net" --entrypoint wget "$image" -qO- "http://$pgw:9091/metrics"
}

# metric NAME: value of unifi_offsite_backup_NAME in the smoke group, empty if absent.
metric() {
	scrape | awk -v n="unifi_offsite_backup_$1" \
		'index($0, n "{") == 1 && /instance="smoke"/ && /namespace="ci"/ && /job="unifi_offsite_backup"/ { print $2 }'
}

push_env=(-e "PUSHGATEWAY_URL=http://$pgw:9091/" -e PUSHGATEWAY_JOB=unifi_offsite_backup
	-e PUSHGATEWAY_NAMESPACE=ci -e PUSHGATEWAY_INSTANCE=smoke)

docker network create "$net" >/dev/null
docker run -d --name "$pgw" --network "$net" "$pushgateway_image" >/dev/null
for _ in $(seq 1 30); do
	scrape >/dev/null 2>&1 && break
	sleep 1
done
scrape >/dev/null || { echo "pushgateway did not start" >&2; exit 1; }

# Empty source is an alarm, not a no-op.
new_case empty
run_script empty -e OFFSITE_RETENTION_DAYS=0
[ "$status" -ne 0 ] || fail empty "expected non-zero exit"
grep -q 'no files under /backup-src' "$work/empty.log" || fail empty "missing error message"

# Plain copy, no retention.
new_case plain
mkdir -p "$src/autobackup"
echo one >"$src/autobackup/a.unf"
echo '{}' >"$src/autobackup/autobackup_meta.json"
run_script plain -e OFFSITE_RETENTION_DAYS=0
[ "$status" -eq 0 ] || fail plain "exit $status"
[ -f "$dest/bucket/unifi/autobackup/a.unf" ] || fail plain "a.unf not copied"
[ -f "$dest/bucket/unifi/autobackup/autobackup_meta.json" ] || fail plain "autobackup_meta.json not copied"

# ext4 volume root: lost+found is root-only and must be skipped, not fatal.
new_case lostfound
mkdir -p "$src/autobackup"
echo one >"$src/autobackup/a.unf"
mkdir "$src/lost+found"
echo hidden >"$src/lost+found/x"
LOSTFOUND_PRIVATE=1
run_script lostfound -e OFFSITE_RETENTION_DAYS=0
unset LOSTFOUND_PRIVATE
[ "$status" -eq 0 ] || fail lostfound "exit $status"
[ -f "$dest/bucket/unifi/autobackup/a.unf" ] || fail lostfound "a.unf not copied"
if find "$dest" -name 'lost+found' | grep -q .; then fail lostfound "lost+found reached the remote"; fi

# Retention: expired local files are not uploaded, expired remote files are pruned.
new_case retention
mkdir -p "$src/autobackup" "$dest/bucket/unifi/autobackup"
echo new >"$src/autobackup/new.unf"
echo old >"$src/autobackup/old.unf"
make_old "$src/autobackup/old.unf"
echo stale >"$dest/bucket/unifi/autobackup/stale.unf"
make_old "$dest/bucket/unifi/autobackup/stale.unf"
run_script retention -e OFFSITE_RETENTION_DAYS=90
[ "$status" -eq 0 ] || fail retention "exit $status"
grep -q 'uploaded 1 file(s)' "$work/retention.log" || fail retention "expected exactly one upload (old.unf must not be uploaded)"
[ -f "$dest/bucket/unifi/autobackup/new.unf" ] || fail retention "new.unf not copied"
[ ! -e "$dest/bucket/unifi/autobackup/old.unf" ] || fail retention "expired old.unf was uploaded"
[ ! -e "$dest/bucket/unifi/autobackup/stale.unf" ] || fail retention "expired stale.unf was not pruned"

# Safety skip: nothing recent on the remote means no prune, and a failed run.
new_case stalled
mkdir -p "$src/autobackup" "$dest/bucket/unifi/autobackup"
echo old >"$src/autobackup/old.unf"
make_old "$src/autobackup/old.unf"
echo stale >"$dest/bucket/unifi/autobackup/stale.unf"
make_old "$dest/bucket/unifi/autobackup/stale.unf"
run_script stalled -e OFFSITE_RETENTION_DAYS=90
[ "$status" -ne 0 ] || fail stalled "expected non-zero exit"
grep -q 'skipping prune' "$work/stalled.log" || fail stalled "missing safety-skip message"
[ -f "$dest/bucket/unifi/autobackup/stale.unf" ] || fail stalled "stale.unf was pruned despite safety skip"

# Crypt: ciphertext names and content on the remote, plaintext round-trip.
new_case crypt
mkdir -p "$src/autobackup"
echo secret-payload >"$src/autobackup/a.unf"
run_script crypt -e OFFSITE_RETENTION_DAYS=90 -e OFFSITE_ENCRYPT=true \
	-e RCLONE_CONFIG_CRYPT_TYPE=crypt -e RCLONE_CONFIG_CRYPT_REMOTE=s3:bucket/unifi \
	-e CRYPT_PASSWORD_PLAIN=correct-horse -e CRYPT_SALT_PLAIN=battery-staple
[ "$status" -eq 0 ] || fail crypt "exit $status"
[ "$(find "$dest/bucket/unifi" -type f | wc -l | tr -d ' ')" -eq 1 ] || fail crypt "expected exactly one remote file"
if find "$dest" -name a.unf | grep -q .; then fail crypt "plaintext filename on remote"; fi
if grep -rq secret-payload "$dest"; then fail crypt "plaintext content on remote"; fi
# shellcheck disable=SC2016 # expanded by the container's shell
roundtrip=$(docker run --rm --user 65534:65534 --read-only --tmpfs /tmp \
	-v "$dest:/dest:ro" -w /dest \
	-e HOME=/tmp -e RCLONE_CONFIG=/dev/null -e RCLONE_CONFIG_S3_TYPE=local \
	-e RCLONE_CONFIG_CRYPT_TYPE=crypt -e RCLONE_CONFIG_CRYPT_REMOTE=s3:bucket/unifi \
	-e P=correct-horse -e S=battery-staple \
	--entrypoint /bin/sh "$image" -c '
		RCLONE_CONFIG_CRYPT_PASSWORD=$(printf %s "$P" | rclone obscure -)
		RCLONE_CONFIG_CRYPT_PASSWORD2=$(printf %s "$S" | rclone obscure -)
		export RCLONE_CONFIG_CRYPT_PASSWORD RCLONE_CONFIG_CRYPT_PASSWORD2
		rclone cat crypt:autobackup/a.unf')
[ "$roundtrip" = secret-payload ] || fail crypt "round-trip got '$roundtrip'"

# Pushgateway, successful run: every gauge pushed with the grouping labels.
new_case push-ok
mkdir -p "$src/autobackup"
printf 'aaaa' >"$src/autobackup/a.unf"
printf 'bbbbbb' >"$src/autobackup/b.unf"
run_script push-ok -e OFFSITE_RETENTION_DAYS=90 "${push_env[@]}"
[ "$status" -eq 0 ] || fail push-ok "exit $status"
grep -q 'pushed metrics' "$work/push-ok.log" || fail push-ok "no push logged"
scrape >"$work/push-ok.metrics"
for name in last_run_timestamp_seconds last_success_timestamp_seconds last_run_success \
	transferred_files transferred_bytes remote_objects remote_bytes prune_skipped \
	newest_remote_object_timestamp_seconds; do
	grep -qx "# TYPE unifi_offsite_backup_$name gauge" "$work/push-ok.metrics" || fail push-ok "no TYPE line for $name"
	grep -q "^# HELP unifi_offsite_backup_$name " "$work/push-ok.metrics" || fail push-ok "no HELP line for $name"
done
[ "$(metric last_run_success)" = 1 ] || fail push-ok "last_run_success=$(metric last_run_success)"
[ "$(metric transferred_files)" = 2 ] || fail push-ok "transferred_files=$(metric transferred_files)"
[ "$(metric transferred_bytes)" = 10 ] || fail push-ok "transferred_bytes=$(metric transferred_bytes)"
[ "$(metric remote_objects)" = 2 ] || fail push-ok "remote_objects=$(metric remote_objects)"
[ "$(metric remote_bytes)" = 10 ] || fail push-ok "remote_bytes=$(metric remote_bytes)"
[ "$(metric prune_skipped)" = 0 ] || fail push-ok "prune_skipped=$(metric prune_skipped)"
[ -n "$(metric newest_remote_object_timestamp_seconds)" ] || fail push-ok "no newest_remote_object_timestamp_seconds"
last_success=$(metric last_success_timestamp_seconds)
[ -n "$last_success" ] || fail push-ok "no last_success_timestamp_seconds"

# Pushgateway, failed run (safety skip): failure recorded, previous success time kept.
new_case push-fail
mkdir -p "$src/autobackup" "$dest/bucket/unifi/autobackup"
echo old >"$src/autobackup/old.unf"
make_old "$src/autobackup/old.unf"
echo stale >"$dest/bucket/unifi/autobackup/stale.unf"
make_old "$dest/bucket/unifi/autobackup/stale.unf"
sleep 1
run_script push-fail -e OFFSITE_RETENTION_DAYS=90 "${push_env[@]}"
[ "$status" -ne 0 ] || fail push-fail "expected non-zero exit"
[ "$(metric last_run_success)" = 0 ] || fail push-fail "last_run_success=$(metric last_run_success)"
[ "$(metric prune_skipped)" = 1 ] || fail push-fail "prune_skipped=$(metric prune_skipped)"
[ "$(metric transferred_files)" = 0 ] || fail push-fail "transferred_files=$(metric transferred_files)"
[ "$(metric last_success_timestamp_seconds)" = "$last_success" ] || fail push-fail "last_success_timestamp_seconds changed on a failed run"

# Terminated mid-copy (activeDeadlineSeconds, node drain): failure pushed on SIGTERM.
new_case terminated
prev_run=$(metric last_run_timestamp_seconds)
head -c 2000000 /dev/zero >"$src/big.unf"
script_args -e OFFSITE_RETENTION_DAYS=90 -e RCLONE_BWLIMIT=10k "${push_env[@]}"
docker run -d --name "$net-terminated" "${args[@]}" >/dev/null
for _ in $(seq 1 20); do
	docker logs "$net-terminated" 2>&1 | grep -q 'local file(s) under' && break
	sleep 0.5
done
sleep 1
docker stop -t 10 "$net-terminated" >/dev/null
status=$(docker wait "$net-terminated")
docker logs "$net-terminated" >"$work/terminated.log" 2>&1
docker rm "$net-terminated" >/dev/null
[ "$status" -eq 143 ] || fail terminated "exit $status, want 143 (137 means SIGTERM was ignored)"
grep -q 'ERROR: terminated' "$work/terminated.log" || fail terminated "missing terminated message"
grep -q 'pushed metrics' "$work/terminated.log" || fail terminated "no push logged"
[ "$(metric last_run_timestamp_seconds)" != "$prev_run" ] || fail terminated "last_run_timestamp_seconds not updated"
[ "$(metric last_run_success)" = 0 ] || fail terminated "last_run_success=$(metric last_run_success)"
[ "$(metric last_success_timestamp_seconds)" = "$last_success" ] || fail terminated "last_success_timestamp_seconds changed on a terminated run"

# Unreachable Pushgateway: warning only, exit status unchanged.
new_case push-down
mkdir -p "$src/autobackup"
echo one >"$src/autobackup/a.unf"
run_script push-down -e OFFSITE_RETENTION_DAYS=90 "${push_env[@]}" -e "PUSHGATEWAY_URL=http://$net-nothing:9091"
[ "$status" -eq 0 ] || fail push-down "exit $status; a push failure must not fail the run"
grep -q 'WARNING: failed to push metrics' "$work/push-down.log" || fail push-down "missing push warning"

if [ "$failures" -gt 0 ]; then
	for log in "$work"/*.log; do
		printf '==== %s\n' "$(basename "$log")" >&2
		cat "$log" >&2
	done
	printf '%d failure(s)\n' "$failures" >&2
	exit 1
fi
echo "offsite backup script tests OK"
