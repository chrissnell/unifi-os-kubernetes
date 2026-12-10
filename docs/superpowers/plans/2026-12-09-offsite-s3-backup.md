# Offsite S3 Backup Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add an optional, default-off `offsiteBackup` CronJob to the chart that rclone-copies the UniFi Network app autobackups (`/var/lib/unifi/backup`) to an S3-compatible bucket (Cloudflare R2 first-class), with optional rclone crypt and age-based pruning, documented in README.md.

**Architecture:** One template (`chart/templates/cronjob-offsite-backup.yaml`) renders a ConfigMap holding `chart/files/offsite-backup.sh` and a CronJob that runs it in the pinned `rclone/rclone` image. rclone is configured only through `RCLONE_CONFIG_<REMOTE>_*` env with `RCLONE_CONFIG=/dev/null`. Credentials come from an existing Secret. The job mounts the autobackup volume read-only and uses a required `podAffinity` to the UniFi pod so it can attach the same RWO volume.

**Tech Stack:** Helm 3 templates, rclone 1.76.1 (Alpine/busybox image), POSIX/busybox `sh`, bash + mikefarah `yq` v4 for test scripts, GitHub Actions.

**Source of truth:** `docs/superpowers/specs/2026-12-08-offsite-s3-backup-design.md`. Read it before starting.

---

## Conventions for whoever executes this

- Stay on branch `feat/offsite-s3-backup`. Do not commit to `main`.
- Commit messages are plain. **No** `Co-Authored-By`, **no** "Generated with", no AI/Claude references.
- Minimal comments: only where they carry context a reader can't get from the code.
- No TODOs, stubs, or skipped/disabled tests. If a test fails, find the root cause.
- Cluster commands that change state (`helm upgrade`, `kubectl create secret`, `kubectl create job`) are **shown to the user to run**. Read-only `kubectl get/exec ls` checks may be run by the implementer.

## Decisions pinned by this plan (the spec left them open)

1. **rclone image tag: `1.76.1`.** Determined 2026-12-09 from Docker Hub (`hub.docker.com/v2/repositories/rclone/rclone/tags`: `1.76.1` is the newest non-floating release tag; `v1.76.1` does not exist on Docker Hub) and GitHub (`gh api repos/rclone/rclone/releases/latest` → `v1.76.1`, published 2026-12-09). Digest at that time: `sha256:62dae32d3bf7a5d665b6bdb184ae8a154f94a4ef3481de0172d9f25768166134`. Image facts checked with `crane config`/`crane export`: Alpine, `/bin/sh` is busybox (no bash), `ENTRYPOINT ["rclone"]`, no `USER` (runs as root by default), `WORKDIR /data`. `rclone obscure -` (password on stdin) and busybox `set -o pipefail` were verified working in this image.
2. **Source readability for UID 65534: confirmed readable** on the live pod `unifi/unifi-5677bff6d4-nrl5m` (2026-12-09): `/var/lib/unifi/backup` and `autobackup/` are `drwxr-xr-x 997:997`, files are `-rw-r--r-- 997:997` (`unifi` user is UID 997). Both volumes are NFSv4 (`nas-apps`). Task 1 re-checks this before relying on it.
3. **Upload window = retention window.** When `retentionDays > 0`, `rclone copy` runs with `--max-age <N>d`. Without this, UniFi's own local retention (the live pod keeps monthly backups back to May 2026, older than 90 days) would make every run re-upload files that the same run's prune then deletes. This is a deliberate refinement of spec step 3; it does not weaken the safety skip (a stalled UniFi uploads nothing new, so the "no recent remote file" check still trips).
4. **Template file name** follows the spec: `chart/templates/cronjob-offsite-backup.yaml` (it holds the ConfigMap and the CronJob).
5. **Shell dialect:** `#!/bin/sh` with `# shellcheck disable=SC3040` on `set -o pipefail`. The rclone image's `/bin/sh` is busybox ash, which supports `pipefail`. `shellcheck shell=busybox` is not used because it needs shellcheck ≥ 0.10.0 and the GitHub `ubuntu-latest` runner ships 0.9.0.
6. **`offsiteBackup.securityContext` replaces** the default container securityContext when non-empty (spec says "overrides"). Merging is avoided because Helm's `mergeOverwrite` cannot override `true` with `false` (e.g. `runAsNonRoot`).
7. **Job tolerations** reuse the chart's top-level `.Values.tolerations`: the job must land on the UniFi pod's node, so it needs the same tolerations. No separate `offsiteBackup.nodeSelector`/`tolerations` values (podAffinity already decides the node).
8. **Extra hardening not in the spec:** `automountServiceAccountToken: false` on the job pod; `jobTemplate.metadata.labels` carry the component label so `kubectl get jobs -l app.kubernetes.io/component=offsite-backup` works (including for jobs made with `kubectl create job --from`).
9. **Plan code was dry-run on 2026-12-09** in a throwaway copy of the chart (outside the repo): the script, template, values block and both test scripts as written below pass `shellcheck` (0.11.0), `helm lint` (3.18.4, feature on and off), the render test, and the Docker smoke test against `rclone/rclone:1.76.1`. Expect them to pass unchanged.
10. **Tests are committed and run in CI**, following the existing `chart-lint.yaml` pattern: `.github/scripts/test-offsite-backup-render.sh` (helm template + yq assertions) and `.github/scripts/test-offsite-backup-script.sh` (runs the real script in the pinned image against rclone's `local` backend, covering copy / retention / safety skip / crypt round-trip).
11. **Chart version** bumps `0.2.16` → `0.2.17` (repo history uses patch bumps for features). Merging the bump to `main` triggers `chart-release.yaml`.

## File structure

| File | Action | Responsibility |
| --- | --- | --- |
| `chart/values.yaml` | Modify (append after `unifiExporter`) | `offsiteBackup` values block |
| `chart/files/offsite-backup.sh` | Create | Run logic: empty-source check, crypt password obscuring, copy, guarded prune, size report |
| `chart/templates/cronjob-offsite-backup.yaml` | Create | `fail` validation, ConfigMap with the script, CronJob |
| `.github/scripts/test-offsite-backup-script.sh` | Create | Docker smoke test of the script with a local-backend remote |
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

# Optional offsite copy of the Network app's autobackups (/var/lib/unifi/backup)
# to an S3-compatible bucket with rclone. Runs as a CronJob that mounts the
# autobackup volume read-only on the UniFi pod's node. See "Offsite backups
# (S3 / Cloudflare R2)" in the README.
offsiteBackup:
  enabled: false
  # Schedule this after UniFi's own autobackup time
  # (Network → Settings → System → Backups).
  schedule: "30 3 * * *"
  timeZone: Etc/UTC
  # Required. Objects are written under <bucket>/<prefix>/.
  bucket: ""
  prefix: unifi
  # rclone S3 provider: Cloudflare (R2), AWS, Minio, Wasabi, Other, ...
  provider: Cloudflare
  # R2 only has "auto".
  region: auto
  # Remote files older than this many days are deleted, and local files older
  # than this are not uploaded. Pruning is skipped when no remote file is newer
  # than this, so a stalled UniFi cannot empty the bucket. 0 keeps everything.
  retentionDays: 90
  credentials:
    # Required. An existing Secret in the release namespace.
    existingSecret: ""
    accessKeyIdKey: accessKeyId
    secretAccessKeyKey: secretAccessKey
    # Key holding the endpoint URL (R2: https://<account-id>.r2.cloudflarestorage.com).
    # Set to "" to omit the endpoint, e.g. for AWS.
    endpointKey: endpoint
  # rclone crypt. Recommended: .unf files contain WiFi PSKs and RADIUS secrets.
  # Losing the password makes the backups unrecoverable.
  encryption:
    enabled: false
    # Empty = credentials.existingSecret.
    existingSecret: ""
    passwordKey: cryptPassword
    # Optional second password (rclone "salt"). If set, restores need it too.
    saltKey: ""
  image:
    repository: rclone/rclone
    tag: "1.76.1"
    pullPolicy: IfNotPresent
  startingDeadlineSeconds: 3600
  # Also bounds how long a run waits Pending when the UniFi pod is not running.
  activeDeadlineSeconds: 3600
  successfulJobsHistoryLimit: 3
  failedJobsHistoryLimit: 3
  # Replaces (does not merge with) the default container securityContext:
  # runAsNonRoot, UID/GID 65534, read-only root filesystem, no privilege
  # escalation, all capabilities dropped.
  securityContext: {}
  resources: {}
  # Extra container env, e.g. RCLONE_EXCLUDE or RCLONE_S3_* tuning.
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

### Task 3: Backup script, with a smoke test written first

**Files:**
- Create: `.github/scripts/test-offsite-backup-script.sh`
- Create: `chart/files/offsite-backup.sh`

- [ ] **Step 1: Write the smoke test**

Create `.github/scripts/test-offsite-backup-script.sh`:

```bash
#!/usr/bin/env bash
# Runs chart/files/offsite-backup.sh in the chart's pinned rclone image, with
# the "s3" remote swapped for rclone's local backend. Needs docker and yq.
set -euo pipefail

repo=$(cd "$(dirname "$0")/../.." && pwd)
script="$repo/chart/files/offsite-backup.sh"
image="$(yq '.offsiteBackup.image.repository' "$repo/chart/values.yaml"):$(yq '.offsiteBackup.image.tag' "$repo/chart/values.yaml")"

[ -f "$script" ] || { echo "missing $script" >&2; exit 1; }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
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
	docker run --rm --user 65534:65534 --read-only --tmpfs /tmp \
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

# Safety skip: nothing recent on the remote means no prune.
new_case stalled
mkdir -p "$src/autobackup" "$dest/bucket/unifi/autobackup"
echo old >"$src/autobackup/old.unf"
make_old "$src/autobackup/old.unf"
echo stale >"$dest/bucket/unifi/autobackup/stale.unf"
make_old "$dest/bucket/unifi/autobackup/stale.unf"
run_script stalled -e OFFSITE_RETENTION_DAYS=90
[ "$status" -eq 0 ] || fail stalled "exit $status"
grep -q 'skipping prune' "$work/stalled.log" || fail stalled "missing safety-skip warning"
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

Requires a running Docker daemon (needed output; implementer runs it).

Run: `.github/scripts/test-offsite-backup-script.sh`
Expected: FAIL with `missing .../chart/files/offsite-backup.sh` and exit 1.

- [ ] **Step 3: Write the script**

Create `chart/files/offsite-backup.sh`:

```sh
#!/bin/sh
# Copies UniFi Network autobackups from /backup-src to the offsite remote.
# Configured entirely through env by templates/cronjob-offsite-backup.yaml.
# shellcheck disable=SC3040 # busybox ash (the rclone image's sh) supports pipefail
set -euo pipefail

src=/backup-src
remote="${OFFSITE_REMOTE:?OFFSITE_REMOTE is not set}"
retention="${OFFSITE_RETENTION_DAYS:-0}"

log() {
	printf '%s offsite-backup: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"
}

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
rclone copy "$src" "$dest" -v "$@"

if [ "$retention" -gt 0 ]; then
	recent=$(rclone lsf -R --files-only --max-age "${retention}d" "$dest" | wc -l)
	if [ "$recent" -eq 0 ]; then
		log "WARNING: no remote file newer than ${retention}d; skipping prune. Is UniFi still writing autobackups?"
	else
		log "$recent remote file(s) newer than ${retention}d; pruning older files"
		rclone delete --min-age "${retention}d" -v "$dest"
	fi
fi

rclone size "$dest"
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
                  value: {{ int $ob.retentionDays | quote }}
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
  --set offsiteBackup.credentials.existingSecret=s --set offsiteBackup.encryption.enabled=true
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

`ubuntu-latest` ships shellcheck, yq (mikefarah v4) and Docker, so no install steps are needed. The job's `timeout-minutes: 5` is enough: the smoke test pulls a ~30 MB image and runs six short containers.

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

The chart can copy the Network app's autobackups to any S3-compatible bucket
on a schedule. It is off by default. Cloudflare R2 is the documented path;
AWS S3, MinIO, Backblaze B2 (S3 API), Wasabi and others work through the same
settings.

### What gets backed up

Everything under `/var/lib/unifi/backup`: the `autobackup/*.unf` files, their
`autobackup_meta.json`, and anything else that sits in that directory (for
example a `.unf` you downloaded manually). MongoDB and the rest of UOS state are
**not** included; restoring a `.unf` into a fresh install is the recovery path.

`.unf` files contain your WiFi passphrases, RADIUS secrets and admin
accounts. Turn on encryption (below) unless the bucket is one you would
trust with those in plain text.

To leave large stray files out, pass an rclone filter through `extraEnv`:

```yaml
offsiteBackup:
  extraEnv:
    - name: RCLONE_EXCLUDE
      value: "*.tgz"
```

### Prerequisites

1. **Autobackups are on in UniFi.** Network → Settings → System → Backups →
   enable Auto Backup and pick a schedule. The chart does not configure this.
2. **Schedule the job after UniFi's backup time.** The default `30 3 * * *`
   (UTC) suits a nightly UniFi backup earlier in the night. If UniFi backs up
   weekly or monthly, a daily job is still fine; it uploads only what is new.
3. **A volume holds the autobackups**: `persistence.backups.enabled: true`
   (recommended) or the default `persistence.data.enabled: true`.

### Cloudflare R2 setup

1. In the Cloudflare dashboard open **R2 Object Storage → Create bucket**. Name
   it (for example `unifi-backups`). Location and storage class defaults are
   fine.
2. Open **R2 Object Storage → Manage API tokens → Create API token**
   (an "Account API token" or "User API token" both work):
   - Permissions: **Object Read & Write**.
   - Specify bucket(s): **Apply to specific buckets only** → your bucket.
   - Create, then copy the **Access Key ID** and **Secret Access Key**. They
     are shown once.
3. Note your endpoint: `https://<account-id>.r2.cloudflarestorage.com`. The
   account ID is on the R2 overview page. Buckets created in a jurisdiction
   use `https://<account-id>.eu.r2.cloudflarestorage.com` (or `.fedramp.`).

A bucket-scoped token cannot list or create buckets. The chart sets rclone's
`no_check_bucket` so that is not a problem.

### Create the Secret

In the release namespace:

```bash
kubectl -n unifi create secret generic unifi-offsite-backup \
  --from-literal=accessKeyId='<access key id>' \
  --from-literal=secretAccessKey='<secret access key>' \
  --from-literal=endpoint='https://<account-id>.r2.cloudflarestorage.com'
```

With encryption, add a crypt password (and optionally a second "salt"
password):

```bash
kubectl -n unifi create secret generic unifi-offsite-backup \
  --from-literal=accessKeyId='<access key id>' \
  --from-literal=secretAccessKey='<secret access key>' \
  --from-literal=endpoint='https://<account-id>.r2.cloudflarestorage.com' \
  --from-literal=cryptPassword="$(openssl rand -base64 32)"
```

> **Save the crypt password somewhere outside the cluster** (a password
> manager). If the cluster and the Secret are lost, the backups cannot be
> decrypted without it. There is no recovery.

The key names are configurable (`credentials.*Key`, `encryption.passwordKey`,
`encryption.saltKey`), and `encryption.existingSecret` can point the crypt
password at a different Secret, so this works with Secrets synced by External
Secrets, Sealed Secrets, etc.

### Values

```yaml
offsiteBackup:
  enabled: true
  bucket: unifi-backups
  prefix: unifi              # objects go under unifi-backups/unifi/
  credentials:
    existingSecret: unifi-offsite-backup
  encryption:
    enabled: true
  retentionDays: 90
```

Other providers:

| Provider | Values |
| --- | --- |
| AWS S3 | `provider: AWS`, `region: <bucket region>`, `credentials.endpointKey: ""` (no `endpoint` key needed in the Secret) |
| MinIO | `provider: Minio`, `region: us-east-1` (or your MinIO region), endpoint in the Secret |
| Backblaze B2, Wasabi, others | `provider: Other` (or the matching rclone provider name), the provider's region and endpoint |

rclone's S3 options not exposed as values can be set with `extraEnv`
(`RCLONE_S3_<OPTION>`), for example `RCLONE_S3_STORAGE_CLASS`.

### Retention

- Each run is an **additive** `rclone copy`. Deleting a file locally never
  deletes it from the bucket.
- With `retentionDays: N` (default 90), after a successful copy the job
  deletes remote files older than N days, and it does not upload local files
  older than N days (they would be deleted straight away). Age is the
  backup file's modification time, which rclone preserves.
- **Safety skip:** if the bucket holds no file newer than N days, the prune is
  skipped and the log says `skipping prune`. A UniFi instance that silently
  stopped writing backups therefore cannot age the bucket down to nothing.
  Watch the job logs for this warning.
- Pick N comfortably larger than UniFi's backup interval (for monthly UniFi
  backups, 90 days keeps about three).
- `retentionDays: 0` keeps everything. Combine it with a bucket lifecycle rule
  (R2: bucket → Settings → Object lifecycle rules) if you prefer the provider
  to expire objects.

### Scheduling and storage notes

- The job mounts the autobackup volume **read-only** and must run on the same
  node as the UniFi pod to attach a `ReadWriteOnce` volume. It uses a required
  pod affinity to the UniFi pod and inherits the chart's `tolerations`.
- If UniFi is not running, the job pod stays Pending until
  `activeDeadlineSeconds` (default 1 hour) and the Job fails, which is
  visible in `kubectl get jobs`.
- `ReadWriteOncePod` volumes cannot be shared with a second pod and are **not
  supported**. `ReadWriteMany` (e.g. NFS) works.
- The container runs as UID 65534 with a read-only root filesystem. The files
  UniFi writes are world-readable (`0644`), so this works by default. If your
  storage makes them unreadable to that UID, override the securityContext
  (it replaces the default entirely):

  ```yaml
  offsiteBackup:
    securityContext:
      runAsUser: 997          # the "unifi" user inside UOS
      runAsGroup: 997
      runAsNonRoot: true
      readOnlyRootFilesystem: true
      allowPrivilegeEscalation: false
      capabilities:
        drop: [ALL]
  ```

### Operations

Run a backup now instead of waiting for the schedule (CronJob name is
`<fullname>-offsite-backup`; with release `unifi` and no overrides,
`unifi-unifi-os-server-offsite-backup`):

```bash
kubectl -n unifi create job --from=cronjob/unifi-unifi-os-server-offsite-backup offsite-backup-manual
kubectl -n unifi logs -f job/offsite-backup-manual
kubectl -n unifi delete job offsite-backup-manual
```

Check recent runs:

```bash
kubectl -n unifi get cronjob,jobs -l app.kubernetes.io/component=offsite-backup
```

A failed Job means one of: no files in the source directory, an rclone error
(credentials, endpoint, bucket), or the pod never scheduled. The pod log says
which.

### Restoring from the bucket

Install [rclone](https://rclone.org/install/) on any machine and configure it
with environment variables, the same way the job does (nothing is written to
disk):

```bash
export RCLONE_CONFIG=/dev/null
export RCLONE_CONFIG_S3_TYPE=s3
export RCLONE_CONFIG_S3_PROVIDER=Cloudflare
export RCLONE_CONFIG_S3_REGION=auto
export RCLONE_CONFIG_S3_ACCESS_KEY_ID='<access key id>'
export RCLONE_CONFIG_S3_SECRET_ACCESS_KEY='<secret access key>'
export RCLONE_CONFIG_S3_ENDPOINT='https://<account-id>.r2.cloudflarestorage.com'

# Unencrypted
rclone lsf -R s3:unifi-backups/unifi/autobackup/
rclone copy s3:unifi-backups/unifi/autobackup/<file>.unf ./
```

Encrypted backups go through a `crypt` remote layered on top:

```bash
export RCLONE_CONFIG_CRYPT_TYPE=crypt
export RCLONE_CONFIG_CRYPT_REMOTE=s3:unifi-backups/unifi
export RCLONE_CONFIG_CRYPT_PASSWORD="$(rclone obscure '<crypt password>')"
# Only if you set encryption.saltKey:
# export RCLONE_CONFIG_CRYPT_PASSWORD2="$(rclone obscure '<salt>')"

rclone lsf -R crypt:autobackup/
rclone copy crypt:autobackup/<file>.unf ./
```

Then load the `.unf` as described in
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

The live release is `unifi` in namespace `unifi`, using `existingClaim: unifi-backups` / `unifi-data` with `persistence.backups.enabled: true`. Its pods are named `unifi-...`, so it likely sets `fullnameOverride: unifi`; check with `helm -n unifi get values unifi` (read-only, implementer may run) and adjust the CronJob name below (`<fullname>-offsite-backup`).

- [ ] **Step 1 (user): Create the R2 bucket and token** per the README section.

- [ ] **Step 2 (user): Create the Secret**

```bash
kubectl -n unifi create secret generic unifi-offsite-backup \
  --from-literal=accessKeyId='<id>' \
  --from-literal=secretAccessKey='<secret>' \
  --from-literal=endpoint='https://<account-id>.r2.cloudflarestorage.com' \
  --from-literal=cryptPassword="$(openssl rand -base64 32)"
```

- [ ] **Step 3 (user): Upgrade with the feature enabled**

```bash
helm -n unifi upgrade unifi ./chart --reset-then-reuse-values \
  --set offsiteBackup.enabled=true \
  --set offsiteBackup.bucket=<bucket> \
  --set offsiteBackup.credentials.existingSecret=unifi-offsite-backup \
  --set offsiteBackup.encryption.enabled=true
```
`--reset-then-reuse-values` (Helm ≥ 3.14) keeps the release's values while taking the new chart's defaults; plain `--reuse-values` would drop the new `offsiteBackup.*` defaults (image, keys) and render a broken CronJob. Alternatively use `-f <the user's values file>` plus the `--set` flags. The UniFi pod template carries only `selectorLabels` + component, so the chart version bump does not restart UniFi.

- [ ] **Step 4 (user): Trigger and watch a run**

```bash
kubectl -n unifi create job --from=cronjob/<fullname>-offsite-backup offsite-backup-manual
kubectl -n unifi get pod -l job-name=offsite-backup-manual -o wide   # same NODE as the UniFi pod
kubectl -n unifi logs -f job/offsite-backup-manual
```
Expected log: `N local file(s) under /backup-src`, `destination s3:<bucket>/unifi (encrypted)`, rclone `Copied (new)` lines, `... pruning older files` or no prune line, then `rclone size` totals. Job `Complete`.

- [ ] **Step 5 (user): Verify objects in R2 and a crypt round-trip**

In the R2 dashboard the bucket shows encrypted object names under `unifi/`. Then, on a workstation, follow README "Restoring from the bucket" (encrypted) to `rclone lsf -R crypt:autobackup/` and `rclone copy` one `.unf` down; confirm its size matches the original on the pod (`kubectl -n unifi exec <unifi-pod> -- ls -l /var/lib/unifi/backup/autobackup`).

- [ ] **Step 6 (user): Clean up the manual job**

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
| Script steps 1-5 (empty check, crypt obscure, copy, guarded prune, size) | 3 |
| rclone env-only config table, optional endpoint | 4 |
| Crypt remote env, separate Secret, optional salt | 4 |
| Values block | 2 |
| `fail` validations (4 cases) | 4 |
| README section items 1-9 + stale path fixes | 6 |
| `helm lint`, template matrix, fail cases, shellcheck | 3, 4, 5, 7 |
| Live R2 test incl. crypt round-trip | 8 |
