# Offsite S3 backups for Network app autobackups

## Goal

Let chart users ship the UniFi Network app's `.unf` autobackups to any
S3-compatible bucket (Cloudflare R2 first-class) by flipping one values block
and creating one Kubernetes Secret. Off by default.

Prior art: the `timescaledb` subchart in `chrissnell/modernweather`
(`packaging/helm/modernweather/charts/timescaledb`): rclone configured purely
via `RCLONE_CONFIG_<REMOTE>_*` env, credentials from an existing Secret with
configurable key names, pinned rclone image, render-time `fail` on missing
required values.

## Scope

- Backs up only `/var/lib/unifi/backup` (Network app autobackups: `autobackup/*.unf`
  and metadata). Not MongoDB, not other UOS application state.
- Does not configure UniFi's autobackup schedule; users set that in the
  Network app (Settings → System → Backups).

## Source cadence

UniFi Network only offers weekly autobackups. The offsite CronJob still runs
daily by default (`30 3 * * *`): the copy is idempotent and cheap, it picks up
each weekly file within a day whatever weekday/time the user chose, and it
also catches upgrade backups (e.g. `10.6.106.unf`). The newest offsite copy is
therefore up to ~8 days old (7 days + 1 day of job slack). `.unf` files are
~90-215 KB each, so 90 days of weekly copies is a few MB.

## Architecture

A `CronJob` (`templates/cronjob-offsite-backup.yaml`) runs
`files/offsite-backup.sh` (shipped in a ConfigMap) in the pinned
`rclone/rclone` image.

### Source volume

Mounted **read-only** at `/backup-src`:

- `persistence.backups.enabled: true` → the backups PVC
  (`unifi-os-server.backupsPVC`), root of the volume.
- otherwise → the data PVC (`unifi-os-server.dataPVC`) with
  `subPath: unifi/backup`.

If neither `persistence.backups.enabled` nor `persistence.data.enabled` is
true, rendering fails.

### Scheduling against an RWO volume

The job pod has a **required** `podAffinity` to pods matching
`unifi-os-server.selectorLabels` + `app.kubernetes.io/component: server`,
`topologyKey: kubernetes.io/hostname`. RWO permits multiple pods on the same
node, so the job attaches the volume the UniFi pod already has.

- Job pod labels: `selectorLabels` + `app.kubernetes.io/component: offsite-backup`
  (never `component: server`, so Services never route to it).
- If UniFi is not running, the pod stays Pending until
  `activeDeadlineSeconds` kills it and the Job fails visibly.
- `ReadWriteOncePod` volumes cannot work with this design; documented in README.

### CronJob settings

- `concurrencyPolicy: Forbid`, `backoffLimit: 1`.
- `startingDeadlineSeconds` and `activeDeadlineSeconds` configurable
  (defaults 3600 / 3600).
- `successfulJobsHistoryLimit` / `failedJobsHistoryLimit` configurable (3/3).
- Pod annotation `checksum/script` = sha256 of the script.
- Container: non-root (rclone image default user may be root; set
  `runAsNonRoot: true`, `runAsUser: 65534`, `fsGroup` not set),
  `readOnlyRootFilesystem: true`, `allowPrivilegeEscalation: false`, drop ALL
  capabilities; `HOME=/tmp`, `/tmp` is an emptyDir.
  - Caveat: the source files must be readable by UID 65534. If UniFi writes
    them `0600` root-owned, run as root instead. Verified during
    implementation against a live pod; `offsiteBackup.securityContext` is
    overridable either way.

## Run behaviour (`files/offsite-backup.sh`)

`set -euo pipefail`. Steps:

1. Fail if `/backup-src` has no files at all (empty source means a wrong
   mount or UniFi never backed up; an alarm, not a no-op).
2. If encryption is enabled, obscure the crypt password(s) with
   `rclone obscure -` (stdin) and export them as `RCLONE_CONFIG_CRYPT_PASSWORD` /
   `RCLONE_CONFIG_CRYPT_PASSWORD2`. The destination remote is then `crypt:`;
   otherwise `s3:<bucket>/<prefix>`.
3. `rclone copy /backup-src <dest> -v --use-json-log --stats 1h`, plus
   `--max-age <N>d` when `retentionDays > 0` (files that old would be pruned
   straight away). Additive only; local deletions never propagate. The final
   JSON stats line gives files/bytes transferred.
4. Newest remote modtime: `rclone lsf -R --files-only --format t
   --time-format unix | sort -n | tail -n 1`.
5. If `retentionDays > 0`:
   - If there is no remote file, or the newest is older than N days, **skip
     pruning and fail the run** (exit 1, after steps 6-7). A stalled UniFi
     must neither empty the bucket nor go unnoticed.
   - Else `rclone delete --min-age <N>d -v <dest>`.
6. `rclone size --json <dest>` for remote objects/bytes.
7. Push metrics if configured (see Metrics), from an EXIT trap so it also
   runs on failure.

Any failing step exits non-zero → failed Job.

## Metrics (optional Pushgateway push)

Off unless `offsiteBackup.metrics.pushgateway.url` is set. The script POSTs
Prometheus text format with busybox `wget --post-file` to
`<url>/metrics/job/<job>/namespace/<release namespace>/instance/<release name>`
at the end of every run, success or failure (EXIT trap). A push failure logs a
warning and does not change the exit status.

Gauges (prefix `unifi_offsite_backup_`), each with HELP/TYPE:
`last_run_timestamp_seconds`, `last_success_timestamp_seconds` (successful runs
only), `last_run_success` (0/1), `transferred_files`, `transferred_bytes`,
`remote_objects`, `remote_bytes`, `prune_skipped` (0/1),
`newest_remote_object_timestamp_seconds`. Only values measured in the run are
pushed.

POST, not PUT: PUT replaces the whole group, POST replaces only the metric
names sent. A failed run does not send `last_success_timestamp_seconds`, so
the previous success time survives. Unmeasured metrics keep their last value.

No PrometheusRule/ServiceMonitor is shipped (the target cluster has no
Prometheus Operator CRDs). README shows plain alert rules: kube-state-metrics
for the job (no successful run in 26h; failed Jobs owned by the CronJob) and
the Pushgateway metric for the data (newest remote object older than 8 days).

## rclone configuration (env only)

`RCLONE_CONFIG=/dev/null`, plus remote `S3`:

| Env | Source |
| --- | --- |
| `RCLONE_CONFIG_S3_TYPE` | `s3` |
| `RCLONE_CONFIG_S3_PROVIDER` | `offsiteBackup.provider` |
| `RCLONE_CONFIG_S3_REGION` | `offsiteBackup.region` |
| `RCLONE_CONFIG_S3_ENV_AUTH` | `false` |
| `RCLONE_CONFIG_S3_ACL` | `private` |
| `RCLONE_CONFIG_S3_NO_CHECK_BUCKET` | `true` (bucket-scoped tokens can't HEAD/create buckets) |
| `RCLONE_CONFIG_S3_ACCESS_KEY_ID` | Secret key `credentials.accessKeyIdKey` |
| `RCLONE_CONFIG_S3_SECRET_ACCESS_KEY` | Secret key `credentials.secretAccessKeyKey` |
| `RCLONE_CONFIG_S3_ENDPOINT` | Secret key `credentials.endpointKey` (optional: omitted when the key name is empty, for AWS) |

When encryption is enabled, remote `CRYPT`:

| Env | Source |
| --- | --- |
| `RCLONE_CONFIG_CRYPT_TYPE` | `crypt` |
| `RCLONE_CONFIG_CRYPT_REMOTE` | `s3:<bucket>/<prefix>` |
| `CRYPT_PASSWORD_PLAIN` | Secret key `encryption.passwordKey` (obscured by script) |
| `CRYPT_SALT_PLAIN` | Secret key `encryption.saltKey`, only if set |

Crypt uses rclone defaults (standard filename encryption).

## Values

```yaml
offsiteBackup:
  enabled: false
  schedule: "30 3 * * *"
  timeZone: Etc/UTC
  bucket: ""
  prefix: unifi
  provider: Cloudflare
  region: auto
  retentionDays: 90         # 0, or >= 8 (weekly source)
  credentials:
    existingSecret: ""
    accessKeyIdKey: accessKeyId
    secretAccessKeyKey: secretAccessKey
    endpointKey: endpoint
  encryption:
    enabled: false
    existingSecret: ""      # empty → credentials.existingSecret
    passwordKey: cryptPassword
    saltKey: ""
  metrics:
    pushgateway:
      url: ""               # empty → no push
      job: unifi_offsite_backup
  image:
    repository: rclone/rclone
    tag: "1.76.1"
    pullPolicy: IfNotPresent
  startingDeadlineSeconds: 3600
  activeDeadlineSeconds: 3600
  successfulJobsHistoryLimit: 3
  failedJobsHistoryLimit: 3
  securityContext: {}       # overrides the hardened default container securityContext
  resources: {}
  extraEnv: []              # e.g. RCLONE_S3_* tuning
```

Image as `repository` + `tag` so Renovate's helm-values manager picks it up.

## Render-time validation (`fail`)

When `offsiteBackup.enabled`:

- `bucket` empty
- `credentials.existingSecret` empty
- `encryption.enabled` and `encryption.passwordKey` empty
- neither `persistence.backups.enabled` nor `persistence.data.enabled`
- `retentionDays` not 0 and below 8 (weekly autobackups would make healthy runs
  fail the safety check)
- `metrics.pushgateway.url` set and `metrics.pushgateway.job` empty

## README

New section **"Offsite backups (S3 / Cloudflare R2)"**, after "Autobackups".
Succinct, plain English, short sentences; no design rationale (that lives
here). Covers: what is and isn't copied and why to encrypt; freshness (weekly
UniFi backups, daily job, ~8 days); turning on UniFi autobackups; R2 bucket and
token; the Secret (and keeping the crypt password safe); values and other
providers; `RCLONE_EXCLUDE` via `extraEnv`; retention (additive copy, prune,
failing safety check, `retentionDays` 0 or ≥ 8, size); checking a run;
co-location and `ReadWriteOncePod`; alerting (job vs data); Pushgateway
metrics; restore with env-only rclone config, then the existing "Restoring a
legacy controller .unf backup" steps.

Also fix stale paths: `README.md` table row and Autobackups section say
`/var/lib/unifi/data/backup`; the real path is `/var/lib/unifi/backup`.

## Testing

- `helm lint chart/`
- `helm template` matrix: backups PVC on/off × encryption on/off; assert
  mount source/subPath, env vars present/absent, affinity labels.
- `helm template` for each `fail` case, asserting the message.
- `shellcheck chart/files/offsite-backup.sh`.
- Docker smoke test of the script against rclone's local backend and a real
  Pushgateway: copy, retention, failing safety check, crypt round-trip,
  metrics on success, `last_success` kept across a failed run, unreachable
  Pushgateway only warns.
- Live test on the homelab cluster with an R2 bucket (user runs): manual job
  trigger, verify objects in bucket, verify crypt round-trip restore.
