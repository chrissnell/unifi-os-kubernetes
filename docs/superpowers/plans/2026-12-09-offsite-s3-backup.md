# Offsite S3 Backup Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add an optional, default-off `offsiteBackup` CronJob to the chart that rclone-copies the UniFi Network app autobackups (`/var/lib/unifi/backup`) to an S3-compatible bucket (Cloudflare R2 first-class), with optional rclone crypt, age-based pruning, and optional Pushgateway metrics, documented in README.md.

**Architecture:** One template (`chart/templates/cronjob-offsite-backup.yaml`) renders a ConfigMap holding `chart/files/offsite-backup.sh` and a CronJob that runs it in the pinned `rclone/rclone` image. rclone is configured only through `RCLONE_CONFIG_<REMOTE>_*` env with `RCLONE_CONFIG=/dev/null`. Credentials come from an existing Secret. The job mounts the autobackup volume read-only and uses a required `podAffinity` to the UniFi pod so it can attach the same RWO volume. UniFi autobackups are weekly; the job runs daily. When `metrics.pushgateway.url` is set, an EXIT trap in the script POSTs gauges to a Pushgateway after every run.

**Tech Stack:** Helm 3 templates, rclone 1.76.1 (Alpine/busybox image), POSIX/busybox `sh` and busybox `wget`, bash + mikefarah `yq` v4 for test scripts, Prometheus Pushgateway v1.11.4 (tests only), GitHub Actions.

**Source of truth:** `docs/superpowers/specs/2026-12-08-offsite-s3-backup-design.md` (revised 2026-12-10 with the user's decisions: safety skip fails the run, weekly source cadence, Pushgateway metrics). Read it before starting.

**README style (user requirement):** succinct, plain English, short sentences, no design rationale. The README text in Task 6 already follows this; keep it that way if you adjust it. Same for `values.yaml` comments.

---

## Conventions for whoever executes this

- Stay on branch `feat/offsite-s3-backup`. Do not commit to `main`.
- Commit messages are plain. **No** `Co-Authored-By`, **no** "Generated with", no AI/Claude references.
- Minimal comments: only where they carry context a reader can't get from the code.
- No TODOs, stubs, or skipped/disabled tests. If a test fails, find the root cause.
- The spec and this plan are already committed (`bf3cb96`). Don't edit the spec during implementation.
- Cluster commands that change state (`helm upgrade`, `kubectl create secret`, `kubectl create job`) are **shown to the user to run**. Read-only `kubectl get/exec ls` checks may be run by the implementer.

## Decisions pinned by this plan (the spec left them open)

1. **rclone image tag: `1.76.1`.** Determined 2026-12-09 from Docker Hub (`hub.docker.com/v2/repositories/rclone/rclone/tags`: `1.76.1` is the newest non-floating release tag; `v1.76.1` does not exist on Docker Hub) and GitHub (`gh api repos/rclone/rclone/releases/latest` → `v1.76.1`, published 2026-12-09). Digest at that time: `sha256:62dae32d3bf7a5d665b6bdb184ae8a154f94a4ef3481de0172d9f25768166134`. Image facts checked with `crane config`/`crane export`: Alpine, `/bin/sh` is busybox (no bash), `ENTRYPOINT ["rclone"]`, no `USER` (runs as root by default), `WORKDIR /data`. `rclone obscure -` (password on stdin) and busybox `set -o pipefail` were verified working in this image.
2. **Source readability for UID 65534: confirmed readable** on the live pod `unifi/unifi-5677bff6d4-nrl5m` (2026-12-09): `/var/lib/unifi/backup` and `autobackup/` are `drwxr-xr-x 997:997`, files are `-rw-r--r-- 997:997` (`unifi` user is UID 997). Both volumes are NFSv4 (`nas-apps`). Task 1 re-checks this before relying on it.
3. **Upload window = retention window.** When `retentionDays > 0`, `rclone copy` runs with `--max-age <N>d`. Without this, UniFi's own local retention (the live pod keeps backups going back months) would make every run re-upload files that the same run's prune then deletes.
4. **Weekly source, daily job.** UniFi only offers weekly autobackups. The CronJob stays daily (`30 3 * * *`): the copy is idempotent and cheap, picks up the weekly file within a day whatever weekday/time the user chose, and also catches upgrade backups (e.g. `10.6.106.unf`). Render-time `fail` when `0 < retentionDays < 8` (or negative): a window shorter than the weekly cadence plus a day would trip the safety check on a healthy install. Default 90 (~13 weekly copies).
5. **Safety skip fails the run.** With `retentionDays > 0`, the script takes the newest remote modtime (`rclone lsf -R --files-only --format t --time-format unix | sort -n | tail -n 1`). If there is none, or it is older than N days, it skips the prune and exits 1 (after measuring remote size and pushing metrics). One listing serves both the safety check and the `newest_remote_object_timestamp_seconds` metric; this replaces the spec's original `lsf --max-age | wc -l` count with the same meaning.
6. **Pushgateway push uses POST, never PUT.** Pushgateway PUT replaces the whole group; POST replaces only the metric names in the body. A failed run omits `last_success_timestamp_seconds` from its body, so with POST the previous success time survives, and `time() - last_success_timestamp_seconds` alerts stay correct. With PUT a single failure would erase it. Consequence, documented in README: metrics a failed run did not measure keep their last value. Grouping key: `/metrics/job/<job>/namespace/<release namespace>/instance/<release name>`. Push is `wget -q -T 10 --header 'Content-Type: text/plain; version=0.0.4' --post-file` (busybox wget in rclone 1.76.1 supports `--post-file`, `--header`, `-T`; verified). The push runs from an EXIT trap, so it happens on success and failure; a push failure logs `WARNING: failed to push metrics` and the script exits with the run's own status.
7. **Transfer stats come from rclone's JSON log.** `rclone copy ... -v --use-json-log --stats 1h` always ends with one line holding `"stats":{..."bytes":N,..."transfers":N...}` (verified, including zero-transfer runs). The script tees that log (job logs are therefore JSON lines for the copy step), takes the last `"stats":{` line with `awk`, and reads the fields with `sed`. Remote totals come from `rclone size --json`.
8. **Template file name** follows the spec: `chart/templates/cronjob-offsite-backup.yaml` (it holds the ConfigMap and the CronJob).
9. **Shell dialect:** `#!/bin/sh` with file-level `# shellcheck disable=SC3040` (pipefail; busybox ash supports it) and `SC2329` (functions only called from the EXIT trap; shellcheck 0.11 flags them, 0.9 does not). `shellcheck shell=busybox` is not used because it needs shellcheck ≥ 0.10.0 and the GitHub `ubuntu-latest` runner ships 0.9.0.
10. **`offsiteBackup.securityContext` replaces** the default container securityContext when non-empty. Merging is avoided because Helm's `mergeOverwrite` cannot override `true` with `false` (e.g. `runAsNonRoot`).
11. **Job tolerations** reuse the chart's top-level `.Values.tolerations`: the job must land on the UniFi pod's node, so it needs the same tolerations.
12. **Extra hardening not in the original spec:** `automountServiceAccountToken: false`; `jobTemplate.metadata.labels` carry the component label so `kubectl get jobs -l app.kubernetes.io/component=offsite-backup` works (including for `kubectl create job --from`).
13. **No chart resources for alerting.** The user's cluster runs the prometheus-community chart without Prometheus Operator CRDs, so no PrometheusRule/ServiceMonitor. README shows plain Prometheus rules (validated with `promtool check rules`).
14. **Plan code was dry-run on 2026-12-10** in a throwaway copy of the chart (outside the repo): the script, template, values block and both test scripts as written below pass `shellcheck` 0.11.0, `helm lint` 3.18.4 (feature off, and on with encryption and Pushgateway), the render test, and the Docker smoke test (rclone/rclone:1.76.1 + prom/pushgateway:v1.11.4, ~7 s once images are cached). Two deliberate template mutations were caught by the render test. Expect everything to pass unchanged.
15. **Tests are committed and run in CI**, following the existing `chart-lint.yaml` pattern: `.github/scripts/test-offsite-backup-render.sh` (helm template + yq assertions) and `.github/scripts/test-offsite-backup-script.sh` (the real script in the pinned image against rclone's `local` backend and a real Pushgateway on a throwaway docker network: copy, retention, failing safety skip, crypt round-trip, metrics on success, POST preserving `last_success` across a failed run, unreachable Pushgateway only warning).
16. **Chart version** bumps `0.2.16` → `0.2.17` (repo history uses patch bumps for features). Merging the bump to `main` triggers `chart-release.yaml`.

## File structure

| File | Action | Responsibility |
| --- | --- | --- |
| `chart/values.yaml` | Modify (append after `unifiExporter`) | `offsiteBackup` values block |
| `chart/files/offsite-backup.sh` | Create | Run logic: empty-source check, crypt password obscuring, copy, guarded prune (fails when nothing recent), size report, Pushgateway push from an EXIT trap |
| `chart/templates/cronjob-offsite-backup.yaml` | Create | `fail` validation (incl. retention ≥ 8, Pushgateway job), ConfigMap with the script, CronJob |
| `.github/scripts/test-offsite-backup-script.sh` | Create | Docker smoke test of the script with a local-backend remote and a real Pushgateway |
| `.github/scripts/test-offsite-backup-render.sh` | Create | `helm template` matrix + `fail` cases with yq assertions |
| `.github/workflows/chart-lint.yaml` | Modify | Run shellcheck + both test scripts in CI |
| `README.md` | Modify | New "Offsite backups (S3 / Cloudflare R2)" section; fix stale `/var/lib/unifi/data/backup` paths (line ~123 table row, line ~256 Autobackups section) |
| `chart/Chart.yaml` | Modify | `version: 0.2.17` |

---

### Task 1: Re-confirm autobackup files are readable by UID 65534

**Files:** none (read-only cluster check).

- [ ] **Step 1: Find the UniFi server pod**

Run:
```bash
kubectl get pods -A -l app.kubernetes.io/name=unifi-os-server,app.kubernetes.io/component=server
```
Expected: one Running pod (at plan time: namespace `unifi`, pod `unifi-5677bff6d4-nrl5m`).

- [ ] **Step 2: Inspect ownership and modes**

Run (substitute the pod name):
```bash
kubectl -n unifi exec <pod> -- sh -c 'ls -lan /var/lib/unifi/backup /var/lib/unifi/backup/autobackup; getent passwd unifi'
```
Expected (as observed at plan time): directories `drwxr-xr-x`, files `-rw-r--r--`, owner `997 997`. Every directory needs `r-x` for "other" and every file `r--` for "other".

- [ ] **Step 3: Decide**

- If "other" has read on all files and `r-x` on all directories → keep the default `runAsUser: 65534`. Proceed.
- If not → stop and report to the user with the `ls -lan` output. The fix is a different default `runAsUser`/`runAsGroup` in Task 4's template (e.g. UID/GID 997, still non-root), but that is the user's call.

No commit for this task.

---

### Task 2: Add the `offsiteBackup` values block

**Files:**
- Modify: `chart/values.yaml` (append at end of file, after the `unifiExporter` block, currently line 314)

- [ ] **Step 1: Append the block**

Append to `chart/values.yaml` (keep one blank line before it):

```yaml

# Copy the Network app's autobackups (/var/lib/unifi/backup) to an S3 or R2
# bucket. See "Offsite backups" in the README.
offsiteBackup:
  enabled: false
  # Daily. UniFi makes autobackups weekly, so a daily run picks up each new one
  # within a day, whatever day and time UniFi uses.
  schedule: "30 3 * * *"
  timeZone: Etc/UTC
  # Required. Files go to <bucket>/<prefix>/.
  bucket: ""
  prefix: unifi
  # rclone S3 provider: Cloudflare, AWS, Minio, Other, ...
  provider: Cloudflare
  region: auto
  # Delete offsite copies older than this many days. 0 keeps everything.
  # Must be 0 or at least 8, because UniFi only backs up weekly.
  retentionDays: 90
  credentials:
    # Required. An existing Secret in the release namespace.
    existingSecret: ""
    accessKeyIdKey: accessKeyId
    secretAccessKeyKey: secretAccessKey
    # Set to "" to leave out the endpoint (AWS).
    endpointKey: endpoint
  encryption:
    enabled: false
    # Empty uses credentials.existingSecret.
    existingSecret: ""
    passwordKey: cryptPassword
    saltKey: ""
  metrics:
    pushgateway:
      # Prometheus Pushgateway URL. Empty means no push.
      url: ""
      job: unifi_offsite_backup
  image:
    repository: rclone/rclone
    tag: "1.76.1"
    pullPolicy: IfNotPresent
  startingDeadlineSeconds: 3600
  # Also how long a run waits for the UniFi pod before failing.
  activeDeadlineSeconds: 3600
  successfulJobsHistoryLimit: 3
  failedJobsHistoryLimit: 3
  # Replaces the default: non-root (UID 65534), read-only root filesystem.
  securityContext: {}
  resources: {}
  # Extra env, e.g. RCLONE_EXCLUDE.
  extraEnv: []
```

- [ ] **Step 2: Verify the chart still lints and renders nothing new**

Run:
```bash
helm lint chart/ && helm template unifi chart/ | grep -c offsite-backup
```
Expected: `1 chart(s) linted, 0 chart(s) failed`, then `0` (grep exits 1; that is the expected "not found").

- [ ] **Step 3: Commit**

```bash
git add chart/values.yaml
git commit -m "feat(chart): add offsiteBackup values"
```

---

### Task 3: Backup script and metrics push, with a smoke test written first

**Files:**
- Create: `.github/scripts/test-offsite-backup-script.sh`
- Create: `chart/files/offsite-backup.sh`

- [ ] **Step 1: Write the smoke test**

Create `.github/scripts/test-offsite-backup-script.sh`:

```bash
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
net="offsite-smoke-$$"
pgw="$net-pgw"
cleanup() {
	docker rm -f "$pgw" >/dev/null 2>&1 || true
	docker network rm "$net" >/dev/null 2>&1 || true
	rm -rf "$work"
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
}

# run_script NAME [docker args...]: sets $status, log in $work/NAME.log.
run_script() {
	local name=$1
	shift
	chmod -R a+rwX "$work"
	set +e
	docker run --rm --network "$net" --user 65534:65534 --read-only --tmpfs /tmp \
		-v "$script:/scripts/offsite-backup.sh:ro" \
		-v "$src:/backup-src:ro" -v "$dest:/dest" -w /dest \
		-e HOME=/tmp -e RCLONE_CONFIG=/dev/null \
		-e RCLONE_CONFIG_S3_TYPE=local \
		-e OFFSITE_REMOTE=s3:bucket/unifi \
		"$@" --entrypoint /bin/sh "$image" /scripts/offsite-backup.sh \
		>"$work/$name.log" 2>&1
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
```

Then: `chmod +x .github/scripts/test-offsite-backup-script.sh`

- [ ] **Step 2: Run it to verify it fails**

Requires a running Docker daemon (needed output; implementer runs it). The first run pulls `rclone/rclone:1.76.1` and `prom/pushgateway:v1.11.4`; the script creates and removes its own docker network and Pushgateway container.

Run: `.github/scripts/test-offsite-backup-script.sh`
Expected: FAIL with `missing .../chart/files/offsite-backup.sh` and exit 1.

- [ ] **Step 3: Write the script**

Create `chart/files/offsite-backup.sh`:

```sh
#!/bin/sh
# Copies UniFi Network autobackups from /backup-src to the offsite remote.
# Configured entirely through env by templates/cronjob-offsite-backup.yaml.
# shellcheck disable=SC2329 # functions run from the EXIT trap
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
		if push_metrics "$rc"; then
			log "pushed metrics to $PUSHGATEWAY_URL"
		else
			log "WARNING: failed to push metrics to $PUSHGATEWAY_URL"
		fi
	fi
	exit "$rc"
}
trap on_exit EXIT

local_files=$(find "$src" -type f | wc -l)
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
rclone copy "$src" "$dest" -v --use-json-log --stats 1h "$@" 2>&1 | tee "$copy_log"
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
```

- [ ] **Step 4: Shellcheck both files**

Run: `shellcheck chart/files/offsite-backup.sh .github/scripts/test-offsite-backup-script.sh`
Expected: no output, exit 0.

- [ ] **Step 5: Run the smoke test to verify it passes**

Run: `.github/scripts/test-offsite-backup-script.sh`
Expected: `offsite backup script tests OK`, exit 0. If a case fails, the script dumps every case log; fix the root cause in `offsite-backup.sh`, never by loosening the assertion.

- [ ] **Step 6: Commit**

```bash
git add chart/files/offsite-backup.sh .github/scripts/test-offsite-backup-script.sh
git commit -m "feat(chart): add offsite backup script and smoke test"
```

---

### Task 4: CronJob template, with render tests written first

**Files:**
- Create: `.github/scripts/test-offsite-backup-render.sh`
- Create: `chart/templates/cronjob-offsite-backup.yaml`

- [ ] **Step 1: Write the render test**

Create `.github/scripts/test-offsite-backup-render.sh`:

```bash
#!/usr/bin/env bash
# helm template assertions for the offsiteBackup CronJob.
# Usage: test-offsite-backup-render.sh [chart-dir]. Needs helm and yq (mikefarah v4).
set -euo pipefail

chart="${1:-chart}"
tpl=templates/cronjob-offsite-backup.yaml
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
failures=0

CJ='select(.kind == "CronJob")'
POD="$CJ | .spec.jobTemplate.spec.template.spec"
CTR="$POD | .containers[0]"
env_of() { printf '%s | .env[] | select(.name == "%s")' "$CTR" "$1"; }

# render FILE [helm args...]: renders only the offsite template with the required values set.
render() {
	local f="$out/$1"
	shift
	helm template unifi "$chart" --show-only "$tpl" \
		--set offsiteBackup.enabled=true \
		--set offsiteBackup.bucket=unifi-bk \
		--set offsiteBackup.credentials.existingSecret=unifi-offsite \
		"$@" >"$f"
}

# eq FILE YQ_EXPR WANT
eq() {
	local got
	got=$(yq "$2" "$out/$1")
	if [[ "$got" != "$3" ]]; then
		printf 'FAIL [%s] %s\n  got:  %q\n  want: %q\n' "$1" "$2" "$got" "$3" >&2
		failures=$((failures + 1))
	fi
}

# expect_fail WANT_MESSAGE [helm args...]
expect_fail() {
	local want=$1 got
	shift
	if got=$(helm template unifi "$chart" "$@" 2>&1); then
		printf 'FAIL expected render error %q, but render succeeded\n' "$want" >&2
		failures=$((failures + 1))
	elif ! grep -qF "$want" <<<"$got"; then
		printf 'FAIL expected render error %q, got:\n%s\n' "$want" "$got" >&2
		failures=$((failures + 1))
	fi
}

# Off by default.
helm template unifi "$chart" >"$out/default.yaml"
if grep -q offsite-backup "$out/default.yaml"; then
	echo "FAIL [default] offsite-backup resources rendered while disabled" >&2
	failures=$((failures + 1))
fi

# Matrix: backups PVC on/off x encryption on/off.
for backups in true false; do
	for crypt in true false; do
		f="backups-$backups-crypt-$crypt.yaml"
		render "$f" --set "persistence.backups.enabled=$backups" --set "offsiteBackup.encryption.enabled=$crypt"

		eq "$f" "$CJ | .metadata.name" unifi-unifi-os-server-offsite-backup
		eq "$f" "$CJ | .spec.schedule" "30 3 * * *"
		eq "$f" "$CJ | .spec.timeZone" Etc/UTC
		eq "$f" "$CJ | .spec.concurrencyPolicy" Forbid
		eq "$f" "$CJ | .spec.startingDeadlineSeconds" 3600
		eq "$f" "$CJ | .spec.successfulJobsHistoryLimit" 3
		eq "$f" "$CJ | .spec.failedJobsHistoryLimit" 3
		eq "$f" "$CJ | .spec.jobTemplate.metadata.labels.\"app.kubernetes.io/component\"" offsite-backup
		eq "$f" "$CJ | .spec.jobTemplate.spec.backoffLimit" 1
		eq "$f" "$CJ | .spec.jobTemplate.spec.activeDeadlineSeconds" 3600
		eq "$f" "$CJ | .spec.jobTemplate.spec.template.metadata.labels.\"app.kubernetes.io/component\"" offsite-backup
		eq "$f" "$CJ | .spec.jobTemplate.spec.template.metadata.labels.\"app.kubernetes.io/instance\"" unifi
		eq "$f" "$CJ | .spec.jobTemplate.spec.template.metadata.annotations.\"checksum/script\" | length" 64
		eq "$f" "$POD | .restartPolicy" Never
		eq "$f" "$POD | .automountServiceAccountToken" false
		eq "$f" "$POD | .affinity.podAffinity.requiredDuringSchedulingIgnoredDuringExecution[0].topologyKey" kubernetes.io/hostname
		eq "$f" "$POD | .affinity.podAffinity.requiredDuringSchedulingIgnoredDuringExecution[0].labelSelector.matchLabels.\"app.kubernetes.io/component\"" server
		eq "$f" "$POD | .affinity.podAffinity.requiredDuringSchedulingIgnoredDuringExecution[0].labelSelector.matchLabels.\"app.kubernetes.io/name\"" unifi-os-server
		eq "$f" "$POD | .affinity.podAffinity.requiredDuringSchedulingIgnoredDuringExecution[0].labelSelector.matchLabels.\"app.kubernetes.io/instance\"" unifi
		eq "$f" "$CTR | .image" rclone/rclone:1.76.1
		eq "$f" "$CTR | .command | join(\" \")" "/bin/sh /scripts/offsite-backup.sh"
		eq "$f" "$CTR | .securityContext.runAsNonRoot" true
		eq "$f" "$CTR | .securityContext.runAsUser" 65534
		eq "$f" "$CTR | .securityContext.readOnlyRootFilesystem" true
		eq "$f" "$CTR | .securityContext.allowPrivilegeEscalation" false
		eq "$f" "$CTR | .securityContext.capabilities.drop[0]" ALL
		eq "$f" "$(env_of HOME) | .value" /tmp
		eq "$f" "$(env_of RCLONE_CONFIG) | .value" /dev/null
		eq "$f" "$(env_of RCLONE_CONFIG_S3_TYPE) | .value" s3
		eq "$f" "$(env_of RCLONE_CONFIG_S3_PROVIDER) | .value" Cloudflare
		eq "$f" "$(env_of RCLONE_CONFIG_S3_REGION) | .value" auto
		eq "$f" "$(env_of RCLONE_CONFIG_S3_ENV_AUTH) | .value" false
		eq "$f" "$(env_of RCLONE_CONFIG_S3_ACL) | .value" private
		eq "$f" "$(env_of RCLONE_CONFIG_S3_NO_CHECK_BUCKET) | .value" true
		eq "$f" "$(env_of RCLONE_CONFIG_S3_ACCESS_KEY_ID) | .valueFrom.secretKeyRef.name" unifi-offsite
		eq "$f" "$(env_of RCLONE_CONFIG_S3_ACCESS_KEY_ID) | .valueFrom.secretKeyRef.key" accessKeyId
		eq "$f" "$(env_of RCLONE_CONFIG_S3_SECRET_ACCESS_KEY) | .valueFrom.secretKeyRef.key" secretAccessKey
		eq "$f" "$(env_of RCLONE_CONFIG_S3_ENDPOINT) | .valueFrom.secretKeyRef.key" endpoint
		eq "$f" "$(env_of OFFSITE_REMOTE) | .value" s3:unifi-bk/unifi
		eq "$f" "$(env_of OFFSITE_RETENTION_DAYS) | .value" 90
		eq "$f" "$(env_of PUSHGATEWAY_URL) | .name" ""
		eq "$f" "$CTR | .volumeMounts[] | select(.name == \"backup-src\") | .mountPath" /backup-src
		eq "$f" "$CTR | .volumeMounts[] | select(.name == \"backup-src\") | .readOnly" true
		eq "$f" "$POD | .volumes[] | select(.name == \"backup-src\") | .persistentVolumeClaim.readOnly" true
		eq "$f" "$POD | .volumes[] | select(.name == \"scripts\") | .configMap.name" unifi-unifi-os-server-offsite-backup
		eq "$f" 'select(.kind == "ConfigMap") | .data."offsite-backup.sh" | test("rclone copy")' true

		if [[ $backups == true ]]; then
			eq "$f" "$POD | .volumes[] | select(.name == \"backup-src\") | .persistentVolumeClaim.claimName" unifi-unifi-os-server-backups
			eq "$f" "$CTR | .volumeMounts[] | select(.name == \"backup-src\") | .subPath" null
		else
			eq "$f" "$POD | .volumes[] | select(.name == \"backup-src\") | .persistentVolumeClaim.claimName" unifi-unifi-os-server-data
			eq "$f" "$CTR | .volumeMounts[] | select(.name == \"backup-src\") | .subPath" unifi/backup
		fi

		if [[ $crypt == true ]]; then
			eq "$f" "$(env_of OFFSITE_ENCRYPT) | .value" true
			eq "$f" "$(env_of RCLONE_CONFIG_CRYPT_TYPE) | .value" crypt
			eq "$f" "$(env_of RCLONE_CONFIG_CRYPT_REMOTE) | .value" s3:unifi-bk/unifi
			eq "$f" "$(env_of CRYPT_PASSWORD_PLAIN) | .valueFrom.secretKeyRef.name" unifi-offsite
			eq "$f" "$(env_of CRYPT_PASSWORD_PLAIN) | .valueFrom.secretKeyRef.key" cryptPassword
			eq "$f" "$(env_of CRYPT_SALT_PLAIN) | .name" ""
		else
			eq "$f" "$(env_of OFFSITE_ENCRYPT) | .value" false
			eq "$f" "$(env_of RCLONE_CONFIG_CRYPT_TYPE) | .name" ""
			eq "$f" "$(env_of RCLONE_CONFIG_CRYPT_REMOTE) | .name" ""
			eq "$f" "$(env_of CRYPT_PASSWORD_PLAIN) | .name" ""
		fi
	done
done

# Separate crypt Secret plus salt.
render crypt-secret.yaml --set offsiteBackup.encryption.enabled=true \
	--set offsiteBackup.encryption.existingSecret=unifi-crypt \
	--set offsiteBackup.encryption.saltKey=cryptSalt
eq crypt-secret.yaml "$(env_of CRYPT_PASSWORD_PLAIN) | .valueFrom.secretKeyRef.name" unifi-crypt
eq crypt-secret.yaml "$(env_of CRYPT_SALT_PLAIN) | .valueFrom.secretKeyRef.name" unifi-crypt
eq crypt-secret.yaml "$(env_of CRYPT_SALT_PLAIN) | .valueFrom.secretKeyRef.key" cryptSalt

# AWS: no endpoint key.
render aws.yaml --set offsiteBackup.provider=AWS --set offsiteBackup.region=us-east-2 \
	--set-string offsiteBackup.credentials.endpointKey=
eq aws.yaml "$(env_of RCLONE_CONFIG_S3_PROVIDER) | .value" AWS
eq aws.yaml "$(env_of RCLONE_CONFIG_S3_REGION) | .value" us-east-2
eq aws.yaml "$(env_of RCLONE_CONFIG_S3_ENDPOINT) | .name" ""

# Prefix handling.
render prefix-empty.yaml --set-string offsiteBackup.prefix=
eq prefix-empty.yaml "$(env_of OFFSITE_REMOTE) | .value" s3:unifi-bk
render prefix-slashes.yaml --set-string offsiteBackup.prefix=/homelab/unifi/
eq prefix-slashes.yaml "$(env_of OFFSITE_REMOTE) | .value" s3:unifi-bk/homelab/unifi

# Retention disabled, existingClaim, extraEnv, resources, tolerations, empty timeZone.
render misc.yaml --set offsiteBackup.retentionDays=0 \
	--set persistence.backups.enabled=true --set persistence.backups.existingClaim=unifi-backups \
	--set 'offsiteBackup.extraEnv[0].name=RCLONE_EXCLUDE' --set-string 'offsiteBackup.extraEnv[0].value=*.tgz' \
	--set offsiteBackup.resources.limits.memory=256Mi \
	--set 'tolerations[0].key=dedicated' --set 'tolerations[0].operator=Exists' \
	--set-string offsiteBackup.timeZone=
eq misc.yaml "$(env_of OFFSITE_RETENTION_DAYS) | .value" 0
eq misc.yaml "$POD | .volumes[] | select(.name == \"backup-src\") | .persistentVolumeClaim.claimName" unifi-backups
eq misc.yaml "$(env_of RCLONE_EXCLUDE) | .value" "*.tgz"
eq misc.yaml "$CTR | .resources.limits.memory" 256Mi
eq misc.yaml "$POD | .tolerations[0].key" dedicated
eq misc.yaml "$CJ | .spec.timeZone" null

# Pushgateway wiring.
render pushgateway.yaml --namespace unifi \
	--set offsiteBackup.metrics.pushgateway.url=http://pushgateway.prometheus.svc:9091
eq pushgateway.yaml "$(env_of PUSHGATEWAY_URL) | .value" http://pushgateway.prometheus.svc:9091
eq pushgateway.yaml "$(env_of PUSHGATEWAY_JOB) | .value" unifi_offsite_backup
eq pushgateway.yaml "$(env_of PUSHGATEWAY_NAMESPACE) | .value" unifi
eq pushgateway.yaml "$(env_of PUSHGATEWAY_INSTANCE) | .value" unifi

# Smallest retention allowed with weekly autobackups.
render retention-8.yaml --set offsiteBackup.retentionDays=8
eq retention-8.yaml "$(env_of OFFSITE_RETENTION_DAYS) | .value" 8

# securityContext override replaces the default outright.
render secctx.yaml --set offsiteBackup.securityContext.runAsUser=0
eq secctx.yaml "$CTR | .securityContext.runAsUser" 0
eq secctx.yaml "$CTR | .securityContext.runAsNonRoot" null

# Render-time validation.
base=(--set offsiteBackup.enabled=true)
expect_fail "offsiteBackup.bucket is required" "${base[@]}" \
	--set offsiteBackup.credentials.existingSecret=unifi-offsite
expect_fail "offsiteBackup.credentials.existingSecret is required" "${base[@]}" \
	--set offsiteBackup.bucket=unifi-bk
expect_fail "offsiteBackup.encryption.passwordKey is required" "${base[@]}" \
	--set offsiteBackup.bucket=unifi-bk --set offsiteBackup.credentials.existingSecret=unifi-offsite \
	--set offsiteBackup.encryption.enabled=true --set-string offsiteBackup.encryption.passwordKey=
expect_fail "offsiteBackup requires persistence.backups.enabled or persistence.data.enabled" "${base[@]}" \
	--set offsiteBackup.bucket=unifi-bk --set offsiteBackup.credentials.existingSecret=unifi-offsite \
	--set persistence.backups.enabled=false --set persistence.data.enabled=false

expect_fail "offsiteBackup.retentionDays must be 0 or at least 8" "${base[@]}" \
	--set offsiteBackup.bucket=unifi-bk --set offsiteBackup.credentials.existingSecret=unifi-offsite \
	--set offsiteBackup.retentionDays=7
expect_fail "offsiteBackup.retentionDays must be 0 or at least 8" "${base[@]}" \
	--set offsiteBackup.bucket=unifi-bk --set offsiteBackup.credentials.existingSecret=unifi-offsite \
	--set offsiteBackup.retentionDays=-1
expect_fail "offsiteBackup.metrics.pushgateway.job is required" "${base[@]}" \
	--set offsiteBackup.bucket=unifi-bk --set offsiteBackup.credentials.existingSecret=unifi-offsite \
	--set offsiteBackup.metrics.pushgateway.url=http://pgw:9091 --set-string offsiteBackup.metrics.pushgateway.job=

if ((failures > 0)); then
	printf '%d failure(s)\n' "$failures" >&2
	exit 1
fi
echo "offsite backup render tests OK"
```

Then: `chmod +x .github/scripts/test-offsite-backup-render.sh`

- [ ] **Step 2: Run it to verify it fails**

Run: `.github/scripts/test-offsite-backup-render.sh chart`
Expected: exits non-zero at the first `render` call with `Error: could not find template templates/cronjob-offsite-backup.yaml in chart`.

- [ ] **Step 3: Write the template**

Create `chart/templates/cronjob-offsite-backup.yaml`:

```yaml
{{- if .Values.offsiteBackup.enabled }}
{{- $ob := .Values.offsiteBackup -}}
{{- $p := .Values.persistence -}}
{{- if not $ob.bucket }}
{{- fail "offsiteBackup.bucket is required when offsiteBackup.enabled is true" }}
{{- end }}
{{- if not $ob.credentials.existingSecret }}
{{- fail "offsiteBackup.credentials.existingSecret is required when offsiteBackup.enabled is true" }}
{{- end }}
{{- if and $ob.encryption.enabled (not $ob.encryption.passwordKey) }}
{{- fail "offsiteBackup.encryption.passwordKey is required when offsiteBackup.encryption.enabled is true" }}
{{- end }}
{{- $retention := int $ob.retentionDays -}}
{{- if and (ne $retention 0) (lt $retention 8) }}
{{- fail "offsiteBackup.retentionDays must be 0 or at least 8: UniFi makes autobackups weekly, so a shorter window fails healthy runs" }}
{{- end }}
{{- if and $ob.metrics.pushgateway.url (not $ob.metrics.pushgateway.job) }}
{{- fail "offsiteBackup.metrics.pushgateway.job is required when offsiteBackup.metrics.pushgateway.url is set" }}
{{- end }}
{{- if not (or $p.backups.enabled $p.data.enabled) }}
{{- fail "offsiteBackup requires persistence.backups.enabled or persistence.data.enabled: no volume holds the autobackups" }}
{{- end }}
{{- $name := printf "%s-offsite-backup" (include "unifi-os-server.fullname" .) | trunc 52 | trimSuffix "-" -}}
{{- $prefix := trimAll "/" (default "" $ob.prefix) -}}
{{- $remote := printf "s3:%s" $ob.bucket -}}
{{- if $prefix }}
{{- $remote = printf "%s/%s" $remote $prefix -}}
{{- end }}
{{- $cryptSecret := default $ob.credentials.existingSecret $ob.encryption.existingSecret -}}
{{- $script := .Files.Get "files/offsite-backup.sh" -}}
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: {{ $name }}
  labels:
    {{- include "unifi-os-server.labels" . | nindent 4 }}
    app.kubernetes.io/component: offsite-backup
data:
  offsite-backup.sh: |
{{ $script | indent 4 }}
---
apiVersion: batch/v1
kind: CronJob
metadata:
  name: {{ $name }}
  labels:
    {{- include "unifi-os-server.labels" . | nindent 4 }}
    app.kubernetes.io/component: offsite-backup
spec:
  schedule: {{ $ob.schedule | quote }}
  {{- with $ob.timeZone }}
  timeZone: {{ . | quote }}
  {{- end }}
  concurrencyPolicy: Forbid
  startingDeadlineSeconds: {{ int $ob.startingDeadlineSeconds }}
  successfulJobsHistoryLimit: {{ int $ob.successfulJobsHistoryLimit }}
  failedJobsHistoryLimit: {{ int $ob.failedJobsHistoryLimit }}
  jobTemplate:
    metadata:
      labels:
        {{- include "unifi-os-server.labels" . | nindent 8 }}
        app.kubernetes.io/component: offsite-backup
    spec:
      backoffLimit: 1
      activeDeadlineSeconds: {{ int $ob.activeDeadlineSeconds }}
      template:
        metadata:
          labels:
            {{- include "unifi-os-server.selectorLabels" . | nindent 12 }}
            app.kubernetes.io/component: offsite-backup
          annotations:
            checksum/script: {{ $script | sha256sum | quote }}
        spec:
          restartPolicy: Never
          automountServiceAccountToken: false
          # Same node as the UniFi pod, so the RWO volume it holds can be attached here too.
          affinity:
            podAffinity:
              requiredDuringSchedulingIgnoredDuringExecution:
                - labelSelector:
                    matchLabels:
                      {{- include "unifi-os-server.selectorLabels" . | nindent 22 }}
                      app.kubernetes.io/component: server
                  topologyKey: kubernetes.io/hostname
          {{- with .Values.tolerations }}
          tolerations:
            {{- toYaml . | nindent 12 }}
          {{- end }}
          containers:
            - name: rclone
              image: {{ printf "%s:%s" $ob.image.repository $ob.image.tag | quote }}
              imagePullPolicy: {{ $ob.image.pullPolicy }}
              command: ["/bin/sh", "/scripts/offsite-backup.sh"]
              workingDir: /tmp
              env:
                - name: HOME
                  value: /tmp
                - name: TMPDIR
                  value: /tmp
                - name: RCLONE_CONFIG
                  value: /dev/null
                - name: RCLONE_CONFIG_S3_TYPE
                  value: s3
                - name: RCLONE_CONFIG_S3_PROVIDER
                  value: {{ $ob.provider | quote }}
                - name: RCLONE_CONFIG_S3_REGION
                  value: {{ $ob.region | quote }}
                - name: RCLONE_CONFIG_S3_ENV_AUTH
                  value: "false"
                - name: RCLONE_CONFIG_S3_ACL
                  value: private
                # Bucket-scoped tokens cannot HEAD or create buckets.
                - name: RCLONE_CONFIG_S3_NO_CHECK_BUCKET
                  value: "true"
                - name: RCLONE_CONFIG_S3_ACCESS_KEY_ID
                  valueFrom:
                    secretKeyRef:
                      name: {{ $ob.credentials.existingSecret | quote }}
                      key: {{ $ob.credentials.accessKeyIdKey | quote }}
                - name: RCLONE_CONFIG_S3_SECRET_ACCESS_KEY
                  valueFrom:
                    secretKeyRef:
                      name: {{ $ob.credentials.existingSecret | quote }}
                      key: {{ $ob.credentials.secretAccessKeyKey | quote }}
                {{- if $ob.credentials.endpointKey }}
                - name: RCLONE_CONFIG_S3_ENDPOINT
                  valueFrom:
                    secretKeyRef:
                      name: {{ $ob.credentials.existingSecret | quote }}
                      key: {{ $ob.credentials.endpointKey | quote }}
                {{- end }}
                - name: OFFSITE_REMOTE
                  value: {{ $remote | quote }}
                - name: OFFSITE_RETENTION_DAYS
                  value: {{ $retention | quote }}
                - name: OFFSITE_ENCRYPT
                  value: {{ if $ob.encryption.enabled }}"true"{{ else }}"false"{{ end }}
                {{- if $ob.encryption.enabled }}
                - name: RCLONE_CONFIG_CRYPT_TYPE
                  value: crypt
                - name: RCLONE_CONFIG_CRYPT_REMOTE
                  value: {{ $remote | quote }}
                - name: CRYPT_PASSWORD_PLAIN
                  valueFrom:
                    secretKeyRef:
                      name: {{ $cryptSecret | quote }}
                      key: {{ $ob.encryption.passwordKey | quote }}
                {{- if $ob.encryption.saltKey }}
                - name: CRYPT_SALT_PLAIN
                  valueFrom:
                    secretKeyRef:
                      name: {{ $cryptSecret | quote }}
                      key: {{ $ob.encryption.saltKey | quote }}
                {{- end }}
                {{- end }}
                {{- with $ob.metrics.pushgateway.url }}
                - name: PUSHGATEWAY_URL
                  value: {{ . | quote }}
                - name: PUSHGATEWAY_JOB
                  value: {{ $ob.metrics.pushgateway.job | quote }}
                - name: PUSHGATEWAY_NAMESPACE
                  value: {{ $.Release.Namespace | quote }}
                - name: PUSHGATEWAY_INSTANCE
                  value: {{ $.Release.Name | quote }}
                {{- end }}
                {{- with $ob.extraEnv }}
                {{- toYaml . | nindent 16 }}
                {{- end }}
              {{- with $ob.resources }}
              resources:
                {{- toYaml . | nindent 16 }}
              {{- end }}
              securityContext:
                {{- if $ob.securityContext }}
                {{- toYaml $ob.securityContext | nindent 16 }}
                {{- else }}
                runAsNonRoot: true
                runAsUser: 65534
                runAsGroup: 65534
                readOnlyRootFilesystem: true
                allowPrivilegeEscalation: false
                capabilities:
                  drop:
                    - ALL
                {{- end }}
              volumeMounts:
                - name: scripts
                  mountPath: /scripts
                  readOnly: true
                - name: tmp
                  mountPath: /tmp
                - name: backup-src
                  mountPath: /backup-src
                  readOnly: true
                  {{- if not $p.backups.enabled }}
                  subPath: unifi/backup
                  {{- end }}
          volumes:
            - name: scripts
              configMap:
                name: {{ $name }}
            - name: tmp
              emptyDir: {}
            - name: backup-src
              persistentVolumeClaim:
                claimName: {{ if $p.backups.enabled }}{{ include "unifi-os-server.backupsPVC" . }}{{ else }}{{ include "unifi-os-server.dataPVC" . }}{{ end }}
                readOnly: true
{{- end }}
```

Notes for the implementer:
- Booleans use `if`/`else` (same truthiness as `deployment.yaml`), not `ternary`, which errors on non-bool input.
- The `subPath: unifi/backup` mirrors `deployment.yaml`, where the data PVC's `unifi` subdirectory is mounted at `/var/lib/unifi`.
- CronJob names are capped at 52 characters (the controller appends a suffix to Job names), hence `trunc 52`.

- [ ] **Step 4: Run the render test to verify it passes**

Run: `.github/scripts/test-offsite-backup-render.sh chart`
Expected: `offsite backup render tests OK`, exit 0. On failure, each line names the case file, the yq expression, and got/want. Fix the template, not the assertion, unless the assertion contradicts the spec or this plan's pinned decisions.

- [ ] **Step 5: Lint with the feature on and off**

Run:
```bash
helm lint chart/
helm lint chart/ --set offsiteBackup.enabled=true --set offsiteBackup.bucket=b \
  --set offsiteBackup.credentials.existingSecret=s --set offsiteBackup.encryption.enabled=true \
  --set offsiteBackup.metrics.pushgateway.url=http://pushgateway:9091
```
Expected: both `1 chart(s) linted, 0 chart(s) failed`.

- [ ] **Step 6: Eyeball one full render**

Run:
```bash
helm template unifi chart/ --show-only templates/cronjob-offsite-backup.yaml \
  --set offsiteBackup.enabled=true --set offsiteBackup.bucket=unifi-bk \
  --set offsiteBackup.credentials.existingSecret=unifi-offsite \
  --set offsiteBackup.encryption.enabled=true
```
Expected: a ConfigMap holding the script (indented 4 spaces), then the CronJob. No blank-line or indentation anomalies. Confirm the embedded script is exact (yq prints one extra trailing newline, hence the `echo`):

```bash
diff <(helm template unifi chart/ --show-only templates/cronjob-offsite-backup.yaml \
         --set offsiteBackup.enabled=true --set offsiteBackup.bucket=b \
         --set offsiteBackup.credentials.existingSecret=s \
       | yq 'select(.kind == "ConfigMap") | .data."offsite-backup.sh"') \
     <(cat chart/files/offsite-backup.sh; echo) && echo CM_MATCH
```
Expected: `CM_MATCH`.

- [ ] **Step 7: Shellcheck the render test**

Run: `shellcheck .github/scripts/test-offsite-backup-render.sh`
Expected: no output, exit 0.

- [ ] **Step 8: Commit**

```bash
git add chart/templates/cronjob-offsite-backup.yaml .github/scripts/test-offsite-backup-render.sh
git commit -m "feat(chart): add offsiteBackup CronJob"
```

---

### Task 5: Wire the tests into CI

**Files:**
- Modify: `.github/workflows/chart-lint.yaml`

- [ ] **Step 1: Add `.github/scripts/**` to both path filters**

In `.github/workflows/chart-lint.yaml`, the `on:` block becomes:

```yaml
on:
  pull_request:
    paths:
      - 'chart/**'
      - '.github/scripts/**'
      - '.github/workflows/chart-lint.yaml'
  push:
    branches: [main]
    paths:
      - 'chart/**'
      - '.github/scripts/**'
```

- [ ] **Step 2: Append three steps to the `lint` job** (after "Render with service labels + annotations")

```yaml
      - name: Shellcheck offsite backup scripts
        run: |
          shellcheck chart/files/offsite-backup.sh \
            .github/scripts/test-offsite-backup-render.sh \
            .github/scripts/test-offsite-backup-script.sh

      - name: Offsite backup render tests
        run: .github/scripts/test-offsite-backup-render.sh chart

      - name: Offsite backup script smoke test
        run: .github/scripts/test-offsite-backup-script.sh
```

`ubuntu-latest` ships shellcheck, yq (mikefarah v4) and Docker, so no install steps are needed.

- [ ] **Step 2b: Raise the job timeout**

In the `lint` job change `timeout-minutes: 5` to `timeout-minutes: 10`. The smoke test pulls two images on a cold runner and runs about a dozen containers; 5 minutes leaves little room for a slow registry pull on top of the existing steps.

- [ ] **Step 3: Validate the workflow YAML**

Run: `yq '.jobs.lint.steps[].name' .github/workflows/chart-lint.yaml`
Expected: the existing step names followed by the three new ones; no parse error.

- [ ] **Step 4: Commit**

```bash
git add .github/workflows/chart-lint.yaml
git commit -m "ci: run offsite backup render and script tests"
```

---

### Task 6: README

**Files:**
- Modify: `README.md` (Architecture table ~line 123; Autobackups section ~lines 254-273; new section inserted after Autobackups, before `## Building locally`)

- [ ] **Step 1: Fix the stale path in the Architecture table**

Replace:
```
| `backups` | `/var/lib/unifi/data/backup`   | Network app autobackups (optional, off by default)    |
```
with:
```
| `backups` | `/var/lib/unifi/backup`        | Network app autobackups (optional, off by default)    |
```

- [ ] **Step 2: Fix the stale path in the Autobackups section and point to the new section**

Replace:
```
UOS Network app autobackups land in `/var/lib/unifi/data/backup/autobackup/`
```
with:
```
UOS Network app autobackups land in `/var/lib/unifi/backup/autobackup/`
```

And after the paragraph ending "Snapshot or replicate that PVC on its own schedule." add:

```
To also ship autobackups off the cluster, see
[Offsite backups (S3 / Cloudflare R2)](#offsite-backups-s3--cloudflare-r2).
```

- [ ] **Step 3: Insert the new section** immediately before `## Building locally`

````markdown
## Offsite backups (S3 / Cloudflare R2)

The chart can copy UniFi's autobackups to an S3-compatible bucket once a day.
It is off by default. The steps below use Cloudflare R2. Other providers work
too.

It copies everything in `/var/lib/unifi/backup`: the `.unf` autobackups and
any other files there. It does not copy MongoDB or other UOS data. To recover,
you restore a `.unf` file.

`.unf` files contain your WiFi passwords and other secrets. Turn on encryption.

### How fresh the offsite copy is

UniFi makes autobackups once a week. The job runs every day, so it picks up
each new backup within a day, whatever day and time UniFi uses. The newest
offsite copy is at most about 8 days old. If UniFi backs up less often, the
copy is older by the same amount.

### 1. Turn on UniFi autobackups

In UniFi: **Network → Settings → System → Backups**, turn on Auto Backup.

### 2. Create an R2 bucket and token

1. In Cloudflare, go to **R2 Object Storage → Create bucket**.
2. Go to **R2 → Manage API tokens → Create API token**. Choose **Object Read &
   Write** and limit it to your bucket.
3. Copy the Access Key ID and Secret Access Key.
4. Your endpoint is `https://<account-id>.r2.cloudflarestorage.com`.

### 3. Create the Secret

```bash
kubectl -n unifi create secret generic unifi-offsite-backup \
  --from-literal=accessKeyId='<access key id>' \
  --from-literal=secretAccessKey='<secret access key>' \
  --from-literal=endpoint='https://<account-id>.r2.cloudflarestorage.com' \
  --from-literal=cryptPassword="$(openssl rand -base64 32)"
```

Keep a copy of the crypt password outside the cluster. Without it, the backups
cannot be decrypted.

### 4. Set values

```yaml
offsiteBackup:
  enabled: true
  bucket: unifi-backups
  credentials:
    existingSecret: unifi-offsite-backup
  encryption:
    enabled: true
```

Other providers:

| Provider | Values |
| --- | --- |
| AWS S3 | `provider: AWS`, `region: <region>`, `credentials.endpointKey: ""` |
| MinIO | `provider: Minio`, endpoint in the Secret |
| Others | `provider: Other`, region and endpoint from your provider |

To skip some files, add an rclone filter:

```yaml
offsiteBackup:
  extraEnv:
    - name: RCLONE_EXCLUDE
      value: "*.tgz"
```

### Retention

- The job only adds files. Deleting a backup in UniFi does not delete it
  offsite.
- Offsite copies older than `retentionDays` (default 90, about 13 weekly
  backups) are deleted. Local files that old are not uploaded.
- If no offsite copy is newer than `retentionDays`, the job deletes nothing and
  fails. This usually means UniFi has stopped making backups.
- `retentionDays` must be 0 (keep everything) or at least 8.
- Each backup is about 100-200 KB, so 90 days takes a few MB.

### Check that it works

```bash
kubectl -n unifi create job --from=cronjob/<fullname>-offsite-backup offsite-backup-now
kubectl -n unifi logs -f job/offsite-backup-now
kubectl -n unifi get cronjob,jobs -l app.kubernetes.io/component=offsite-backup
```

`<fullname>` is `<release>-unifi-os-server`, or your `fullnameOverride`.

The job runs on the same node as the UniFi pod. It fails if UniFi is not
running. `ReadWriteOncePod` volumes are not supported.

The job runs as UID 65534. If it cannot read the backup files, set
`offsiteBackup.securityContext`. It replaces the default.

### Alerting

There are two kinds of alert:

- **Job alerts** tell you the backup job is failing. They use kube-state-metrics.
- **Data alerts** tell you the newest offsite copy is too old. They need the
  Pushgateway metrics below.

Example Prometheus rules (for the prometheus-community chart, put them under
`serverFiles.alerting_rules.yml`):

```yaml
groups:
  - name: unifi-offsite-backup
    rules:
      - alert: UnifiOffsiteBackupJobNotSucceeding
        expr: time() - kube_cronjob_status_last_successful_time{cronjob=~".*-offsite-backup"} > 26 * 3600
        labels:
          severity: warning
        annotations:
          summary: The UniFi offsite backup job has not succeeded in 26 hours.
      - alert: UnifiOffsiteBackupJobFailed
        expr: |
          kube_job_status_failed > 0
            and on (namespace, job_name) kube_job_owner{owner_kind="CronJob", owner_name=~".*-offsite-backup"}
            and on (namespace, job_name) (time() - kube_job_created < 86400)
        labels:
          severity: warning
        annotations:
          summary: A UniFi offsite backup job failed.
      - alert: UnifiOffsiteBackupStale
        expr: time() - unifi_offsite_backup_newest_remote_object_timestamp_seconds > 8 * 86400
        labels:
          severity: warning
        annotations:
          summary: The newest offsite UniFi backup is more than 8 days old.
```

The 26-hour rule is about the daily job. The 8-day rule is about the data:
UniFi backs up weekly, plus one day of slack.

### Pushgateway metrics (optional)

```yaml
offsiteBackup:
  metrics:
    pushgateway:
      url: http://<pushgateway-service>.<namespace>.svc:9091
```

After every run, whether it worked or not, the job pushes these gauges. They
are grouped by `job`, `namespace` and `instance` (the release name). If the
push fails, the job logs a warning and its result does not change.

| Metric (`unifi_offsite_backup_` prefix) | Meaning |
| --- | --- |
| `last_run_timestamp_seconds` | When the last run ended |
| `last_success_timestamp_seconds` | When the last successful run ended |
| `last_run_success` | 1 if the last run worked, else 0 |
| `transferred_files`, `transferred_bytes` | Uploaded by the last run |
| `remote_objects`, `remote_bytes` | Total stored offsite |
| `prune_skipped` | 1 if deletes were skipped because no offsite copy was recent |
| `newest_remote_object_timestamp_seconds` | Time of the newest offsite copy |

If a run fails early, metrics it did not measure keep their last value.
Prometheus must scrape the Pushgateway with `honor_labels: true`. The
prometheus-community chart does this already.

### Restore

Install [rclone](https://rclone.org/install/), then:

```bash
export RCLONE_CONFIG=/dev/null
export RCLONE_CONFIG_S3_TYPE=s3 RCLONE_CONFIG_S3_PROVIDER=Cloudflare RCLONE_CONFIG_S3_REGION=auto
export RCLONE_CONFIG_S3_ACCESS_KEY_ID='<access key id>'
export RCLONE_CONFIG_S3_SECRET_ACCESS_KEY='<secret access key>'
export RCLONE_CONFIG_S3_ENDPOINT='https://<account-id>.r2.cloudflarestorage.com'

# Without encryption:
rclone lsf -R s3:unifi-backups/unifi/autobackup/
rclone copy s3:unifi-backups/unifi/autobackup/<file>.unf ./

# With encryption (add RCLONE_CONFIG_CRYPT_PASSWORD2 if you set a salt):
export RCLONE_CONFIG_CRYPT_TYPE=crypt RCLONE_CONFIG_CRYPT_REMOTE=s3:unifi-backups/unifi
export RCLONE_CONFIG_CRYPT_PASSWORD="$(rclone obscure '<crypt password>')"
rclone lsf -R crypt:autobackup/
rclone copy crypt:autobackup/<file>.unf ./
```

Then load the file as described in
[Restoring a legacy controller `.unf` backup](#restoring-a-legacy-controller-unf-backup).
````

- [ ] **Step 4: Check the anchors resolve**

Run:
```bash
grep -n -E '^## (Offsite backups \(S3 / Cloudflare R2\)|Restoring a legacy controller `\.unf` backup)$' README.md
grep -n 'var/lib/unifi/data/backup' README.md
```
Expected: both headings found; the second grep prints nothing. (GitHub anchors: `#offsite-backups-s3--cloudflare-r2`, `#restoring-a-legacy-controller-unf-backup`.)

- [ ] **Step 5: Commit**

```bash
git add README.md
git commit -m "docs: document offsite S3/R2 backups and fix autobackup path"
```

---

### Task 7: Version bump and full verification sweep

**Files:**
- Modify: `chart/Chart.yaml` (`version: 0.2.16` → `version: 0.2.17`)

- [ ] **Step 1: Bump the chart version**

In `chart/Chart.yaml` change `version: 0.2.16` to `version: 0.2.17`. Leave `appVersion` alone.

- [ ] **Step 2: Run every check**

```bash
helm lint chart/
helm template unifi chart/ > /dev/null
shellcheck chart/files/offsite-backup.sh .github/scripts/test-offsite-backup-render.sh .github/scripts/test-offsite-backup-script.sh
.github/scripts/test-offsite-backup-render.sh chart
.github/scripts/test-offsite-backup-script.sh
```
Expected: lint passes, default render succeeds, shellcheck silent, `offsite backup render tests OK`, `offsite backup script tests OK`.

- [ ] **Step 3: Confirm the default render matches `main` apart from the chart label**

```bash
git worktree add scratch/main-wt main
helm template unifi scratch/main-wt/chart > scratch/render-main.yaml
helm template unifi chart/ > scratch/render-branch.yaml
diff scratch/render-main.yaml scratch/render-branch.yaml
git worktree remove scratch/main-wt
```
Expected: the only differences are `helm.sh/chart: unifi-os-server-0.2.16` → `unifi-os-server-0.2.17` lines. No new objects with default values. (`scratch/` is gitignored.)

- [ ] **Step 4: Commit**

```bash
git add chart/Chart.yaml
git commit -m "chore(chart): bump chart to 0.2.17"
```

---

### Task 8: Live test on the homelab cluster (user runs these)

**Files:** none. Present these commands to the user; do not run the mutating ones yourself.

The live release is `unifi` in namespace `unifi`, deployed with `-f ~/kube/apps/unifi/values.yaml` (not a git repo). That file sets `fullnameOverride: unifi` and `persistence.backups.enabled: true` with `existingClaim: unifi-backups`, so the CronJob is `unifi-offsite-backup` and the source is the root of the `unifi-backups` PVC.

**Image pinning trap.** Released charts have `image.digest` stamped in by `chart-release.yaml`; the in-repo `chart/values.yaml` keeps it empty. Upgrading the live release from `./chart` without a digest renders `ghcr.io/chrissnell/unifi-os-server:5.1.42` instead of the pinned `@sha256:...`. That changes the UniFi pod template and triggers a `Recreate` rollout (controller downtime, possibly a different image). Step 4 therefore pins the digest the live pod already runs.

- [ ] **Step 1 (user): Create the R2 bucket and token** per the README section.

- [ ] **Step 2 (user): Create the Secret**

```bash
kubectl -n unifi create secret generic unifi-offsite-backup \
  --from-literal=accessKeyId='<id>' \
  --from-literal=secretAccessKey='<secret>' \
  --from-literal=endpoint='https://<account-id>.r2.cloudflarestorage.com' \
  --from-literal=cryptPassword="$(openssl rand -base64 32)"
```

- [ ] **Step 3: Find the Pushgateway service** (read-only, implementer may run)

```bash
kubectl -n prometheus get svc -o wide | grep -i pushgateway
```
Use its name and port as `<pushgateway-svc>:<port>` below (prometheus-community default: `prometheus-prometheus-pushgateway:9091`).

- [ ] **Step 4a: Read the live image digest** (read-only, implementer may run)

```bash
kubectl -n unifi get deploy unifi -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'
```
Expected: `ghcr.io/chrissnell/unifi-os-server@sha256:<64 hex>`. Use the `sha256:...` part as `<digest>` below.

- [ ] **Step 4b: Confirm the upgrade leaves the UniFi Deployment alone** (read-only, implementer may run)

```bash
mkdir -p scratch
helm -n unifi get manifest unifi \
  | yq 'select(.kind == "Deployment") | .spec.template' > scratch/live-podtemplate.yaml
helm template unifi ./chart -n unifi -f ~/kube/apps/unifi/values.yaml --set image.digest=<digest> \
  --show-only templates/deployment.yaml | yq '.spec.template' > scratch/new-podtemplate.yaml
diff scratch/live-podtemplate.yaml scratch/new-podtemplate.yaml && echo POD_TEMPLATE_UNCHANGED
```
Expected: `POD_TEMPLATE_UNCHANGED`. If there is any diff, stop and show it to the user; the upgrade would restart UniFi.

- [ ] **Step 4c (user): Upgrade with the feature enabled**

UniFi's weekly autobackup runs at 06:30 UTC on this install, so the job runs daily at 07:30 UTC.

```bash
helm -n unifi upgrade unifi ./chart -f ~/kube/apps/unifi/values.yaml \
  --set image.digest=<digest> \
  --set offsiteBackup.enabled=true \
  --set offsiteBackup.bucket=<bucket> \
  --set offsiteBackup.credentials.existingSecret=unifi-offsite-backup \
  --set offsiteBackup.encryption.enabled=true \
  --set-string offsiteBackup.schedule='30 7 * * *' \
  --set offsiteBackup.metrics.pushgateway.url=http://<pushgateway-svc>.prometheus.svc:<port>
```
The `--set` flags are temporary for the live test. After the chart is released, move the `offsiteBackup` block into `~/kube/apps/unifi/values.yaml` and deploy the released tarball as usual; that drops the manual `image.digest`.

- [ ] **Step 5 (user): Trigger and watch a run**

```bash
kubectl -n unifi create job --from=cronjob/unifi-offsite-backup offsite-backup-manual
kubectl -n unifi get pod -l job-name=offsite-backup-manual -o wide   # same NODE as the UniFi pod
kubectl -n unifi logs -f job/offsite-backup-manual
```
Expected log: `N local file(s) under /backup-src`, `destination s3:<bucket>/unifi (encrypted)`, rclone JSON log lines with `"msg":"Copied (new)"`, `uploaded N file(s), N bytes`, `newest remote file is within 90d; pruning older files`, `remote holds N object(s), N bytes`, `pushed metrics to ...`. Job `Complete`.

- [ ] **Step 6 (user): Verify objects in R2, a crypt round-trip, and the metrics**

In the R2 dashboard the bucket shows encrypted object names under `unifi/`. Then, on a workstation, follow README "Restore" (encrypted) to `rclone lsf -R crypt:autobackup/` and `rclone copy` one `.unf` down; confirm its size matches the original on the pod (`kubectl -n unifi exec <unifi-pod> -- ls -l /var/lib/unifi/backup/autobackup`). In Prometheus, query `unifi_offsite_backup_last_run_success` (expect `1`) and `time() - unifi_offsite_backup_newest_remote_object_timestamp_seconds` (expect under 8 days). Optionally add the README alert rules to the prometheus-community values.

- [ ] **Step 7 (user): Clean up the manual job**

```bash
kubectl -n unifi delete job offsite-backup-manual
```

No commit for this task.

---

## Spec coverage check

| Spec item | Task |
| --- | --- |
| CronJob + ConfigMap script, pinned rclone image | 3, 4 |
| Source volume: backups PVC root, else data PVC `subPath: unifi/backup`, read-only | 4 |
| Fail when neither backups nor data persistence | 4 |
| Required podAffinity to `component: server`, job label `component: offsite-backup` | 4 |
| `concurrencyPolicy: Forbid`, `backoffLimit: 1`, deadlines, history limits | 4 |
| `checksum/script` annotation | 4 |
| Hardened non-root securityContext, `HOME=/tmp`, `/tmp` emptyDir, overridable | 4 |
| UID 65534 readability verified on live pod | 1 |
| Script steps 1-5 (empty check, crypt obscure, copy, guarded prune that fails the run, size) | 3 |
| Pushgateway push on success and failure, POST semantics, push failure only warns | 3 (smoke test), 4 (env wiring) |
| Weekly source cadence: daily schedule, retention ≥ 8 `fail` | 2, 4 |
| rclone env-only config table, optional endpoint | 4 |
| Crypt remote env, separate Secret, optional salt | 4 |
| Values block | 2 |
| `fail` validations (bucket, secret, passwordKey, no volume, retention < 8, Pushgateway job) | 4 |
| README section (incl. freshness, alerting, Pushgateway) + stale path fixes | 6 |
| `helm lint`, template matrix, fail cases, shellcheck | 3, 4, 5, 7 |
| Live R2 test incl. crypt round-trip | 8 |
