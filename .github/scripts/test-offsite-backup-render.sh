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
		eq "$f" 'select(.kind == "ConfigMap") | .data."offsite-backup.sh" | test("run_rclone - copy ")' true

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

# Affinity selector must match the UniFi pod's labels exactly.
affinity_matches() {
	local name=$1 f="$out/$1" want got
	shift
	helm template unifi "$chart" \
		--set offsiteBackup.enabled=true --set offsiteBackup.bucket=unifi-bk \
		--set offsiteBackup.credentials.existingSecret=unifi-offsite "$@" >"$f"
	want=$(yq 'select(.kind == "Deployment" and .spec.template.metadata.labels."app.kubernetes.io/component" == "server") | .spec.template.metadata.labels | to_entries | sort_by(.key) | .[] | .key + "=" + .value' "$f")
	got=$(yq "$POD | .affinity.podAffinity.requiredDuringSchedulingIgnoredDuringExecution[0].labelSelector.matchLabels | to_entries | sort_by(.key) | .[] | .key + \"=\" + .value" "$f")
	if [[ -z "$want" || "$got" != "$want" ]]; then
		printf 'FAIL [%s] affinity matchLabels differ from Deployment pod labels\n  got:  %q\n  want: %q\n' "$name" "$got" "$want" >&2
		failures=$((failures + 1))
	fi
}
affinity_matches affinity-default.yaml
affinity_matches affinity-overrides.yaml --set nameOverride=foo --set fullnameOverride=bar

# Long release names keep the -offsite-backup suffix.
render longname.yaml --set fullnameOverride=abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefgh
eq longname.yaml "$CJ | .metadata.name | test(\"-offsite-backup$\")" true
eq longname.yaml "$CJ | .metadata.name | length <= 52" true

# Chart-level imagePullSecrets reach the job pod.
render pullsecrets.yaml --set 'imagePullSecrets[0].name=regcred'
eq pullsecrets.yaml "$POD | .imagePullSecrets[0].name" regcred
render nopullsecrets.yaml
eq nopullsecrets.yaml "$POD | .imagePullSecrets" null

# retentionDays accepts ints from --set and values files.
printf 'offsiteBackup:\n  retentionDays: 30\n' >"$out/ret.values.yaml"
render retention-file.yaml -f "$out/ret.values.yaml"
eq retention-file.yaml "$(env_of OFFSITE_RETENTION_DAYS) | .value" 30
render retention-90.yaml --set offsiteBackup.retentionDays=90
eq retention-90.yaml "$(env_of OFFSITE_RETENTION_DAYS) | .value" 90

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
expect_fail "offsiteBackup.retentionDays must be a whole number of days" "${base[@]}" \
	--set offsiteBackup.bucket=unifi-bk --set offsiteBackup.credentials.existingSecret=unifi-offsite \
	--set-string offsiteBackup.retentionDays=90d
expect_fail "offsiteBackup.retentionDays must be a whole number of days" "${base[@]}" \
	--set offsiteBackup.bucket=unifi-bk --set offsiteBackup.credentials.existingSecret=unifi-offsite \
	--set offsiteBackup.retentionDays=null
expect_fail "offsiteBackup.metrics.pushgateway.job is required" "${base[@]}" \
	--set offsiteBackup.bucket=unifi-bk --set offsiteBackup.credentials.existingSecret=unifi-offsite \
	--set offsiteBackup.metrics.pushgateway.url=http://pgw:9091 --set-string offsiteBackup.metrics.pushgateway.job=

if ((failures > 0)); then
	printf '%d failure(s)\n' "$failures" >&2
	exit 1
fi
echo "offsite backup render tests OK"
