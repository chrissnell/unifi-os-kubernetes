# unifi-os-kubernetes

Self-hosted **UniFi OS Server** on Docker and Kubernetes — built end-to-end
from the official Ubiquiti installer, with no third-party base images.

[![Build status](https://github.com/chrissnell/unifi-os-kubernetes/actions/workflows/build-image.yaml/badge.svg)](https://github.com/chrissnell/unifi-os-kubernetes/actions/workflows/build-image.yaml)
[![Release check](https://github.com/chrissnell/unifi-os-kubernetes/actions/workflows/release-check.yaml/badge.svg)](https://github.com/chrissnell/unifi-os-kubernetes/actions/workflows/release-check.yaml)

## What this is

[UniFi OS Server](https://blog.ui.com/article/introducing-unifi-os-server) is
Ubiquiti's modern self-hosted UniFi platform. It replaces the legacy UniFi
Network controller and ships a unified OS with the Network app, Identity Hub,
Site Magic SD-WAN, organizations, and more.

Ubiquiti distributes UOS only as a Linux self-extracting `.run` installer
that drops a Podman image on the host. This repository:

1. Polls Ubiquiti's official firmware API daily and detects new releases.
2. Runs the official installer on a GitHub-hosted runner, extracts the
   Podman image, and re-publishes it as `ghcr.io/chrissnell/uosserver` for
   both `linux/amd64` and `linux/arm64`.
3. Layers a small entrypoint on top to produce a runnable
   `ghcr.io/chrissnell/unifi-os-server` image.
4. Ships a clean, configurable **Helm chart** for running it in Kubernetes.

The image and chart are unaffiliated with Ubiquiti. UOS itself remains
Ubiquiti software under their EULA.

## Why a custom image

There is another commonly-used image out there, [`lemker/unifi-os-server`](https://github.com/lemker/unifi-os-server),
and I'm sure the image works fine, but its `uosserver` base layer is built and hosted on a
single contributor's GHCR account with no published Dockerfile (because the
image *cannot* be expressed as a Dockerfile — it comes from Ubiquiti's
installer). His project also has no Helm chart for Kubernetes users.

This project owns the full build pipeline so the supply chain is
auditable end-to-end, and it has a Helm chart to make it easier to install.

## Quick start (Docker)

```bash
docker run -d --name unifi-os-server \
  --cgroupns=host \
  --cap-add NET_ADMIN --cap-add NET_RAW \
  --tmpfs /run:exec --tmpfs /run/lock --tmpfs /tmp:exec \
  --tmpfs /var/lib/journal --tmpfs /var/opt/unifi/tmp:size=64m \
  -v /sys/fs/cgroup:/sys/fs/cgroup:rw \
  -v unifi-data:/data \
  -v unifi-persistent:/persistent \
  -v unifi-srv:/srv \
  -v unifi-unifi:/var/lib/unifi \
  -v unifi-mongo:/var/lib/mongodb \
  -v unifi-log:/var/log \
  -p 11443:443 -p 8080:8080 -p 3478:3478/udp -p 10003:10003/udp \
  ghcr.io/chrissnell/unifi-os-server:latest
```

See [`docker/docker-compose.yaml`](docker/docker-compose.yaml) for a
fully-annotated reference.

## Quick start (Helm)

```bash
helm repo add unifi-os https://chrissnell.github.io/unifi-os-kubernetes
helm install unifi unifi-os/unifi-os-server \
  --namespace unifi --create-namespace \
  --set systemIp=unifi.example.com \
  --set service.type=LoadBalancer
```

Or directly from the repo (no chart-releaser needed):

```bash
git clone https://github.com/chrissnell/unifi-os-kubernetes
helm install unifi ./unifi-os-kubernetes/chart \
  --namespace unifi --create-namespace \
  -f my-values.yaml
```

Minimal `my-values.yaml`:

```yaml
systemIp: unifi.example.com

service:
  type: LoadBalancer
  loadBalancerIP: 10.0.0.10

persistence:
  data:
    storageClass: longhorn
    size: 30Gi
  mongo:
    storageClass: longhorn
    size: 10Gi
```

## Architecture

UOS is a **monolithic appliance image**. A single container runs systemd as
PID 1 and starts the bundled service stack:

| Component  | Role                            |
| ---------- | ------------------------------- |
| nginx      | TLS termination + web UI        |
| MongoDB    | Network app database            |
| PostgreSQL | UOS shell database              |
| RabbitMQ   | Inter-service messaging         |
| Java       | Network application             |
| Go         | Site Supervisor, Identity Hub, … |

There is no documented mechanism to point UOS at an external MongoDB. The
chart accepts that constraint and instead splits state across **three
optional PVCs** so the database, app data, and autobackups can be sized,
snapshotted, and restored independently:

| PVC       | Mount                          | Contains                                              |
| --------- | ------------------------------ | ----------------------------------------------------- |
| `data`    | `/persistent`, `/data`, `/srv`, `/var/lib/unifi`, `/var/log`, `/etc/rabbitmq/ssl` | UOS app state, configs, logs, RabbitMQ certs |
| `mongo`   | `/var/lib/mongodb`             | Bundled MongoDB datadir                               |
| `backups` | `/var/lib/unifi/backup`        | Network app autobackups (optional, off by default)    |

### Container requirements

Because UOS runs systemd, the container needs:

- `cgroupns=host` (or `--cgroup=host` in compose).
- `securityContext.privileged: true` and `NET_ADMIN` + `NET_RAW` caps.
- A bind mount of `/sys/fs/cgroup` from the host.
- tmpfs mounts for `/run`, `/run/lock`, `/tmp`, `/var/lib/journal`,
  `/var/opt/unifi/tmp`.

The chart wires all of this for you.

## Ports

| Port  | Proto | Purpose                          | Default in chart |
| ----- | ----- | -------------------------------- | ---------------- |
| 443   | TCP   | Web UI / API                     | enabled          |
| 8080  | TCP   | Device communication / inform    | enabled          |
| 3478  | UDP   | STUN                             | enabled          |
| 10003 | UDP   | L2 device discovery              | enabled          |
| 8443  | TCP   | Legacy Network app port          | optional         |
| 8444  | TCP   | Hotspot HTTPS portal             | optional         |
| 8880  | TCP   | Hotspot HTTP redirect            | optional         |
| 8881  | TCP   | Hotspot HTTP redirect            | optional         |
| 8882  | TCP   | Hotspot HTTP redirect            | optional         |
| 5005  | TCP   | RTP voice                        | optional         |
| 9543  | TCP   | Identity Hub                     | optional         |
| 6789  | TCP   | Mobile speedtest                 | optional         |
| 11084 | TCP   | Site Supervisor                  | optional         |
| 5671  | TCP   | AMQPS                            | optional         |
| 5514  | UDP   | Syslog                           | optional         |

Toggle each via `ports.<name>.enabled` in values.

## TLS via cert-manager

If you run cert-manager in your cluster, the chart can issue and rotate the
ingress TLS certificate for you:

```yaml
ingress:
  enabled: true
  host: unifi.example.com

certManager:
  enabled: true
  issuerRef:
    name: letsencrypt-prod         # ClusterIssuer name
    kind: ClusterIssuer
  dnsNames:
    - unifi.example.com
```

The chart creates a `Certificate` whose secret feeds the ingress automatically.
This controls the secret in front of the ingress only — UniFi's bundled nginx
keeps managing its own internal cert for device-facing TLS.

## Prometheus metrics

Enable the bundled [unpoller](https://github.com/unpoller/unpoller) exporter to
expose UOS metrics on `:9130`:

```yaml
unifiExporter:
  enabled: true
  config:
    apiKey: "your-uos-api-key"     # generate at Settings → Admins & Users
  serviceMonitor:
    enabled: true                  # if you run the Prometheus Operator
```

Three auth modes:

| Mode | Set | Notes |
|------|-----|-------|
| API key | `unifiExporter.config.apiKey` | Recommended on UOS 4+. |
| Username + password | `unifiExporter.config.username` + `password` | Local **Viewer** admin. |
| Pre-existing Secret | `unifiExporter.existingSecret.name` | Mount creds from ESO/Vault — chart reads `password` and/or `api-key` keys. |

The exporter URL defaults to the in-cluster webui Service
(`https://<release>-unifi-os-server-webui.<ns>.svc.cluster.local`); override
with `unifiExporter.config.url` if you want it to scrape a different endpoint.

## Restoring a legacy controller `.unf` backup

UOS's bundled Network app accepts `.unf` autobackups produced by older
self-hosted UniFi Network controllers (versions 5.x through 10.x).

1. Bring the chart up clean.
2. Wait for the Network app to be reachable in the UI.
3. Open **Network → Settings → System → Backup → Restore Backup**.
4. Upload the `.unf` file. UOS will load it into the bundled MongoDB.

There's no need to manipulate Mongo dumps directly.

### Re-adopting devices after a restore

After restoring a backup, your devices may still hold an adoption key
from the old controller and refuse to talk to UOS. They'll show up as
disconnected in the device list. When that happens:

1. **Factory-reset the device physically.** Hold the reset button until
   the LED blinks the reset pattern. Software reset from the old
   controller doesn't always clear the adoption state.
2. **Remove the stale entry from UOS.** In the UI, click the device, open
   its settings, and use the **Remove** button. This clears the old
   adoption record so the device can be re-adopted fresh.
3. **SSH to the device.** Default credentials are `ubnt` / `ubnt`:
   ```
   ssh ubnt@<device-ip>
   ```
4. **Point the device at UOS** with `set-inform`. The URL must be `http`
   (not `https`), on port `8080`, with the `/inform` path:
   ```
   set-inform http://<uos-host>:8080/inform
   ```
   `<uos-host>` is the IP or hostname your devices can reach UOS on —
   typically `systemIp` from your values.yaml, or the LoadBalancer IP of
   the `communication` (8080) service.
5. The device will show up under **Network → Devices** as **Pending
   Adoption** within a few seconds. Click **Adopt**. UOS pushes config
   and the device reboots.
6. If the device doesn't appear within a minute, re-run `set-inform`
   from the SSH session. Adoption sometimes drops the inform URL
   mid-flight and a second nudge brings it back.

Once adopted, UOS owns the inform URL and you won't need SSH again for
that device.

## Autobackups

UOS Network app autobackups land in `/var/lib/unifi/backup/autobackup/`
inside the container. By default that directory is on the `data` PVC, so
backups persist with the rest of UOS state.

For a stronger safety net, enable a separate `backups` PVC that overlays
just that path:

```yaml
persistence:
  backups:
    enabled: true
    storageClass: nfs-client
    size: 50Gi
```

Now autobackups can live on different (typically slower, cheaper, more
frequently-snapshotted) storage from the rest of UOS state. Snapshot or
replicate that PVC on its own schedule.

To also ship autobackups off the cluster, see
[Offsite backups (S3 / Cloudflare R2)](#offsite-backups-s3--cloudflare-r2).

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
kubectl -n unifi get cronjob -l app.kubernetes.io/component=offsite-backup
kubectl -n unifi create job --from=cronjob/<name> offsite-backup-now
kubectl -n unifi logs -f job/offsite-backup-now
kubectl -n unifi get jobs -l app.kubernetes.io/component=offsite-backup
```

`<name>` is the CronJob name from the first command.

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
          kube_job_status_condition{condition="Failed",status="true"} == 1
            and on (namespace, job_name) kube_job_owner{owner_kind="CronJob", owner_name=~".*-offsite-backup"}
            and on (namespace, job_name) (time() - kube_job_created < 86400)
        labels:
          severity: warning
        annotations:
          summary: A UniFi offsite backup job failed.
      - alert: UnifiOffsiteBackupStale
        expr: time() - unifi_offsite_backup_newest_remote_object_timestamp_seconds > 9 * 86400
        labels:
          severity: warning
        annotations:
          summary: The newest offsite UniFi backup is more than 9 days old.
```

The 26-hour rule is about the daily job. The 9-day rule is about the data:
UniFi backs up weekly, the job can take a day to copy it, plus one day of slack.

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

# With encryption (set RCLONE_CONFIG_CRYPT_PASSWORD2 the same way if you set a salt):
export RCLONE_CONFIG_CRYPT_TYPE=crypt RCLONE_CONFIG_CRYPT_REMOTE=s3:unifi-backups/unifi
read -rs CRYPT_PW   # type the crypt password, then Enter
export RCLONE_CONFIG_CRYPT_PASSWORD="$(printf %s "$CRYPT_PW" | rclone obscure -)"
rclone lsf -R crypt:autobackup/
rclone copy crypt:autobackup/<file>.unf ./
```

Then load the file as described in
[Restoring a legacy controller `.unf` backup](#restoring-a-legacy-controller-unf-backup).

## Building locally

```bash
# Builds the application layer on top of the published uosserver base.
docker build -t local/unifi-os-server docker/

# Lint and render the chart.
helm lint chart/
helm template unifi chart/ > /tmp/render.yaml
```

## Update flow

`release-check.yaml` runs daily and:

1. Calls `https://fw-update.ubnt.com/api/firmware-latest` for the
   release-channel UOS version on each architecture.
2. Compares against the version pinned in `docker/Dockerfile`.
3. If new, runs the installer on amd64 and arm64 runners, extracts the
   Podman image, pushes per-arch tags, and stitches them into a multi-arch
   manifest.
4. Opens a PR bumping `UOSSERVER_TAG` and `UOS_SERVER_VERSION`.
5. Merging the PR triggers `build-image.yaml`, which publishes a new
   `unifi-os-server` tag.
6. `chart-release.yaml` then pins the released chart to that image's
   immutable content digest (`image.digest`) before publishing, so every
   chart version maps 1:1 to one image build.

Because released charts reference the image by digest, a `helm upgrade`
always changes the pod's image ref and rolls it — even with the default
`pullPolicy: IfNotPresent`. This closes the trap where two chart versions
shared a mutable `appVersion` tag (e.g. `0.2.8` and `0.2.9` both pinned
`5.1.37`) and a node's cached image was never replaced on upgrade. The
in-repo `values.yaml` leaves `image.digest` empty so local/dev checkouts
still float on the `appVersion` tag.

## Upgrading from chart 0.2.18 or earlier

UOS Server 6.x keeps Network app data in `/data/unifi/data` instead of
`/var/lib/unifi`. On first boot of chart 0.2.22 or later, the container
copies your data to the new location and logs each step with a
`[network-data-migration]` prefix. Network 11 then converts it to its new
database format, which can take several minutes. The old copy in
`/var/lib/unifi` is left in place.

Charts 0.2.19 to 0.2.21 skip this copy, so the Network app starts empty.
If you upgraded to one of them, upgrade to 0.2.22 or later and check the
container log. If it reports data in both locations, set
`UNIFI_FORCE_LEGACY_MIGRATION=true` (Helm: `extraEnv`) and restart to
switch back to your original data. The data in `/data/unifi/data` is
renamed, not deleted. Remove the variable once the Network app is healthy.

## Network app updates

The image bakes in the Network app at the version Ubiquiti ships with
this UOS Server release. **Don't use the "Update" button in the UI.**

Network app upgrades happen by image bump. We check Ubiquiti daily and
publish a new [`unifi-os-server`](https://github.com/chrissnell/unifi-os-kubernetes/pkgs/container/unifi-os-server)
image when a new Network app is released. Pull the new image and restart
the pod.

If you do click the in-UI updater, the new `.deb` lands on the data PVC
and UOS replays it on every container start — so the upgrade sticks. The
cost is that your Network app version no longer matches what's pinned in
the image, and the next image bump won't downgrade you back. To roll back
to the image's version after an in-UI update:

```
kubectl exec -n unifi <pod> -- rm /persistent/dpkg/bullseye/packages/unifi_*.deb
kubectl rollout restart deploy/<release>
```

## Contributing

Issues and PRs welcome. Please don't open issues for UOS bugs themselves —
those should go to Ubiquiti.

## Credits

Several improvements in this repo (the discovery-shim approach for silencing
`uos-discovery-client` polling, `Restart=no` drop-ins for the stub
`uos-discovery-client` / `uos-agent` services, the bundled unpoller exporter,
and a few other touches) were inspired by prior work in
[ConnorsApps/unifi-os-helm](https://github.com/ConnorsApps/unifi-os-helm).
Thanks to [@ConnorsApps](https://github.com/ConnorsApps) for the ideas.

## License

This repo is MIT-licensed (see [LICENSE](LICENSE)). The packaged UOS
software is © Ubiquiti Inc. and remains under the
[Ubiquiti EULA](https://www.ui.com/legal/).
