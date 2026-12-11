#!/bin/sh
# Copies UniFi Network autobackups from /backup-src to the offsite remote.
# Configured entirely through env by templates/cronjob-offsite-backup.yaml.
# shellcheck disable=SC2317,SC2329 # functions run from the EXIT trap
# shellcheck disable=SC3040 # busybox ash (the rclone image's sh) supports pipefail
set -euo pipefail

src=/backup-src
remote="${OFFSITE_REMOTE:?OFFSITE_REMOTE is not set}"
retention="${OFFSITE_RETENTION_DAYS:-0}"
copy_log=/tmp/rclone-copy.jsonl
metrics_file=/tmp/metrics.prom
prefix=unifi_offsite_backup

# Filled in as they are measured; only measured values are pushed.
transferred_files=""
transferred_bytes=""
remote_objects=""
remote_bytes=""
newest_remote=""
prune_skipped=""

log() {
	printf '%s offsite-backup: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"
}

# json_num KEY JSON: a numeric field from one line of rclone JSON output.
json_num() {
	printf '%s' "$2" | sed -n "s/.*\"$1\":\([0-9][0-9]*\).*/\1/p"
}

# gauge NAME HELP VALUE: one gauge in Prometheus text format; nothing if VALUE is empty.
gauge() {
	[ -n "$3" ] || return 0
	printf '# HELP %s_%s %s\n# TYPE %s_%s gauge\n%s_%s %s\n' \
		"$prefix" "$1" "$2" "$prefix" "$1" "$prefix" "$1" "$3"
}

push_metrics() {
	now=$(date +%s)
	if [ "$1" -eq 0 ]; then
		success=1
		last_success=$now
	else
		success=0
		last_success=""
	fi
	{
		gauge last_run_timestamp_seconds "Unix time the last run finished." "$now"
		gauge last_success_timestamp_seconds "Unix time the last successful run finished." "$last_success"
		gauge last_run_success "1 if the last run succeeded, else 0." "$success"
		gauge transferred_files "Files uploaded by the last run." "$transferred_files"
		gauge transferred_bytes "Bytes uploaded by the last run." "$transferred_bytes"
		gauge remote_objects "Objects under the remote prefix after the last run." "$remote_objects"
		gauge remote_bytes "Bytes under the remote prefix after the last run." "$remote_bytes"
		gauge prune_skipped "1 if the last run skipped pruning because no remote file was recent." "$prune_skipped"
		gauge newest_remote_object_timestamp_seconds "Modification time of the newest remote object." "$newest_remote"
	} >"$metrics_file"
	# POST replaces only the metric names sent, so a failed run (which omits
	# last_success_timestamp_seconds) keeps the previous success time. PUT would erase it.
	wget -q -T 10 -O /dev/null \
		--header 'Content-Type: text/plain; version=0.0.4' \
		--post-file "$metrics_file" \
		"${PUSHGATEWAY_URL%/}/metrics/job/${PUSHGATEWAY_JOB}/namespace/${PUSHGATEWAY_NAMESPACE}/instance/${PUSHGATEWAY_INSTANCE}"
}

on_exit() {
	rc=$?
	trap - EXIT
	if [ -n "${PUSHGATEWAY_URL:-}" ]; then
		url_safe=${PUSHGATEWAY_URL#*://}
		url_safe=${url_safe#*@}
		if push_metrics "$rc"; then
			log "pushed metrics to $url_safe"
		else
			log "WARNING: failed to push metrics to $url_safe"
		fi
	fi
	exit "$rc"
}
trap on_exit EXIT

local_files=$(find "$src" -path "$src/lost+found" -prune -o -type f -print | wc -l)
if [ "$local_files" -eq 0 ]; then
	log "ERROR: no files under $src; wrong volume, or UniFi has never written an autobackup"
	exit 1
fi
log "$local_files local file(s) under $src"

if [ "${OFFSITE_ENCRYPT:-false}" = "true" ]; then
	RCLONE_CONFIG_CRYPT_PASSWORD=$(printf '%s' "${CRYPT_PASSWORD_PLAIN:?CRYPT_PASSWORD_PLAIN is not set}" | rclone obscure -)
	export RCLONE_CONFIG_CRYPT_PASSWORD
	if [ -n "${CRYPT_SALT_PLAIN:-}" ]; then
		RCLONE_CONFIG_CRYPT_PASSWORD2=$(printf '%s' "$CRYPT_SALT_PLAIN" | rclone obscure -)
		export RCLONE_CONFIG_CRYPT_PASSWORD2
	fi
	unset CRYPT_PASSWORD_PLAIN CRYPT_SALT_PLAIN
	dest="crypt:"
	log "destination $remote (encrypted)"
else
	dest="$remote"
	log "destination $remote"
fi

# Files past the retention window would be pruned right after upload.
if [ "$retention" -gt 0 ]; then
	set -- --max-age "${retention}d"
else
	set --
fi
# JSON log so the final stats line can be read back for metrics.
rclone copy "$src" "$dest" --exclude '/lost+found/**' -v --use-json-log --stats 1h "$@" 2>&1 | tee "$copy_log"
stats=$(awk '/"stats":\{/ { line = $0 } END { print line }' "$copy_log")
transferred_files=$(json_num transfers "$stats")
transferred_bytes=$(json_num bytes "$stats")
log "uploaded ${transferred_files:-?} file(s), ${transferred_bytes:-?} bytes"

newest_remote=$(rclone lsf -R --files-only --format t --time-format unix "$dest" | sort -n | tail -n 1)

status=0
prune_skipped=0
if [ "$retention" -gt 0 ]; then
	cutoff=$(($(date +%s) - retention * 86400))
	if [ -z "$newest_remote" ] || [ "$newest_remote" -lt "$cutoff" ]; then
		prune_skipped=1
		status=1
		log "ERROR: no remote file newer than ${retention}d; skipping prune. Is UniFi still writing autobackups?"
	else
		log "newest remote file is within ${retention}d; pruning older files"
		rclone delete --min-age "${retention}d" -v "$dest"
	fi
fi

size=$(rclone size --json "$dest")
remote_objects=$(json_num count "$size")
remote_bytes=$(json_num bytes "$size")
log "remote holds ${remote_objects:-?} object(s), ${remote_bytes:-?} bytes"

exit "$status"
