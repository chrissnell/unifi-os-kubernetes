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
   `rclone obscure` and export them as `RCLONE_CONFIG_CRYPT_PASSWORD` /
   `RCLONE_CONFIG_CRYPT_PASSWORD2`. The destination remote is then `crypt:`;
   otherwise `s3:<bucket>/<prefix>`.
3. `rclone copy /backup-src <dest> -v`. Additive only; local deletions never
   propagate.
4. If `retentionDays > 0` (only reached after a successful copy):
   - Count remote files with `rclone lsf -R --files-only --max-age <N>d`.
   - If zero, log a warning and **skip** pruning (prevents a stalled UniFi
     from emptying the bucket).
   - Else `rclone delete --min-age <N>d -v <dest>`.
5. `rclone size <dest>` for the log.

Any failing step exits non-zero → failed Job.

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
  retentionDays: 90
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
  image:
    repository: rclone/rclone
    tag: <pinned at implementation time to current stable>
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

## README

New section **"Offsite backups (S3 / Cloudflare R2)"**, after "Autobackups":

1. What is and isn't backed up; .unf contains secrets (WiFi PSKs, RADIUS)
   so recommend encryption.
2. Prerequisite: UniFi autobackups enabled in the Network app; schedule the
   job after UniFi's backup time.
3. Cloudflare R2 walkthrough: create bucket, create R2 API token with
   Object Read & Write scoped to that bucket, endpoint format
   `https://<account-id>.r2.cloudflarestorage.com`.
4. `kubectl create secret generic` example (with and without `cryptPassword`),
   and a warning that losing the crypt password makes backups unrecoverable.
5. Values example for R2; note on other providers (`provider: AWS` with empty
   `endpointKey`, `Minio`, `Other`, etc.).
6. Retention semantics: additive copy, `retentionDays` prune, the
   no-recent-files safety skip, `retentionDays: 0` + bucket lifecycle rules
   alternative.
7. Scheduling note: job co-locates with the UniFi pod; `ReadWriteOncePod`
   unsupported; job fails if UniFi isn't running.
8. Operations: trigger now with
   `kubectl create job --from=cronjob/<release>-unifi-os-server-offsite-backup ...`,
   view logs, check `kubectl get jobs`.
9. Restore: `rclone copy` down (plain and crypt, with a local env-based
   config example), then the existing "Restoring a legacy controller .unf
   backup" steps.

Also fix stale paths: `README.md` table row and Autobackups section say
`/var/lib/unifi/data/backup`; the real path is `/var/lib/unifi/backup`.

## Testing

- `helm lint chart/`
- `helm template` matrix: backups PVC on/off × encryption on/off; assert
  mount source/subPath, env vars present/absent, affinity labels.
- `helm template` for each `fail` case, asserting the message.
- `shellcheck chart/files/offsite-backup.sh`.
- Live test on the homelab cluster with an R2 bucket (user runs): manual job
  trigger, verify objects in bucket, verify crypt round-trip restore.
