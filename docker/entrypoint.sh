#!/bin/bash
# UniFi OS Server container entrypoint.
#
# Prepares per-container state (UUID, version string, log/data dirs) and then
# hands control to systemd, which boots the bundled UOS service stack
# (mongodb, postgresql, rabbitmq, nginx, java network app, go services, ...).

set -euo pipefail

DATA_DIR="${UOS_DATA_DIR:-/data}"

# 1. Persist a stable UOS_UUID across container restarts.
if [ ! -f "$DATA_DIR/uos_uuid" ]; then
    if [ -n "${UOS_UUID:-}" ]; then
        echo "Persisting supplied UOS_UUID=$UOS_UUID"
        printf '%s' "$UOS_UUID" > "$DATA_DIR/uos_uuid"
    else
        RAW_UUID=$(cat /proc/sys/kernel/random/uuid)
        # Force the version nibble to 5 so UOS treats the id as a v5 UUID.
        UOS_UUID=$(echo "$RAW_UUID" | sed 's/./5/15')
        echo "Generated UOS_UUID=$UOS_UUID"
        printf '%s' "$UOS_UUID" > "$DATA_DIR/uos_uuid"
    fi
fi

# 2. Write the UOS identity files the bundled services expect.
# /usr/lib/version is the firmware version string read by `uos runnable`.
# /usr/lib/app_model is the console model key ubnt-tools passes to unifi-core
# (APP_MODEL=$(cat /usr/lib/app_model)) for its boardSysIds lookup; when it's
# missing the model resolves to "" and unifi-core crash-loops on boot with
# `Unsupported console model: ""` (issue #18). UOSSERVER (sysid 0xae01) matches
# the prefix in the version string above. /usr/lib/product_name is read
# unconditionally by ubnt-tools (non-fatal, but noisy when absent).
echo "Setting UOS_SERVER_VERSION=${UOS_SERVER_VERSION}"
echo "UOSSERVER.0000000.${UOS_SERVER_VERSION}.0000000.000000.0000" > /usr/lib/version
echo "UOSSERVER" > /usr/lib/app_model
echo "UniFi OS Server" > /usr/lib/product_name

# 3. Map dpkg arch to UOS firmware platform.
ARCH="$(dpkg --print-architecture)"
case "$ARCH" in
    amd64) FIRMWARE_PLATFORM=linux-x64 ;;
    arm64) FIRMWARE_PLATFORM=arm64 ;;
    *)
        echo "Unsupported architecture: $ARCH" >&2
        exit 1
        ;;
esac
echo "Setting FIRMWARE_PLATFORM=$FIRMWARE_PLATFORM"
echo "$FIRMWARE_PLATFORM" > /usr/lib/platform

# 4. UOS expects an eth0; alias it to tap0 if present (macvlan setups).
if [ ! -d /sys/devices/virtual/net/eth0 ] && [ -d /sys/devices/virtual/net/tap0 ]; then
    ip link add name eth0 link tap0 type macvlan
    ip link set eth0 up
fi

# 5. Ensure runtime directories exist with correct ownership.
ensure_dir() {
    local path="$1" owner="$2" mode="$3"
    if [ ! -d "$path" ]; then
        mkdir -p "$path"
    fi
    chown -R "$owner" "$path"
    chmod "$mode" "$path"
}

ensure_dir /var/log/nginx     nginx:nginx     755
ensure_dir /var/log/mongodb   mongodb:mongodb 755
ensure_dir /var/log/rabbitmq  rabbitmq:rabbitmq 755

# /var/lib/mongodb needs to be owned by mongodb AND not world-writable.
# When the path comes from a freshly-provisioned NFS PV the default mode is
# often 0777, which mongod refuses (and on some NFS servers the underlying
# uid mapping then refuses subsequent lock-file stats). Force-chown and
# chmod to 0770 so the bundled mongod boots cleanly.
mkdir -p /var/lib/mongodb
chown -R mongodb:mongodb /var/lib/mongodb || true
chmod 0770 /var/lib/mongodb || true

#
# Fix/adjust ownership to prevent issues when the postgres users id changed
# Based on https://github.com/chrissnell/unifi-os-kubernetes/issues/41
#
fix_postgres_owner() {
    local path="$1"
    [ -d "$path" ] || return 0
    find "$path" \( ! -user postgres -o ! -group postgres \) \
        -exec chown -h postgres:postgres {} + \
        || echo "WARNING: could not fix PostgreSQL ownership in $path" >&2
}

for cluster in "$DATA_DIR"/postgresql/*/*/; do
    fix_postgres_owner "$cluster"
done
fix_postgres_owner /var/log/postgresql

# 5b. Move Network app data to where UOS 6.x expects it.
# UOS 5.x linked /usr/lib/unifi/data to /var/lib/unifi; UOS 6.x links it to
# /data/unifi/data. Without this the first 6.x boot finds no data and the
# Network app starts as a fresh install. The legacy copy is left in place.
LEGACY_NET_DIR=/var/lib/unifi
NET_DIR="$(readlink /usr/lib/unifi/data 2>/dev/null || true)"
NET_DIR="${NET_DIR:-$LEGACY_NET_DIR}"
NET_MARKER="$NET_DIR/.migrated-from-var-lib-unifi"

netlog()  { echo "[network-data-migration] $*"; }
netwarn() { echo "[network-data-migration] WARNING: $*" >&2; }
netfail() { echo "[network-data-migration] ERROR: $*" >&2; exit 1; }

migrate_legacy_network_data() {
    [ "$NET_DIR" != "$LEGACY_NET_DIR" ] || return 0
    [ -d "$LEGACY_NET_DIR/db" ] || return 0
    [ ! -e "$NET_MARKER" ] || return 0

    if [ -e "$NET_DIR" ]; then
        if [ -d "$NET_DIR/db" ] && [ "${UNIFI_FORCE_LEGACY_MIGRATION:-false}" != "true" ]; then
            netwarn "Network data exists in both $LEGACY_NET_DIR (legacy) and $NET_DIR (current)."
            netwarn "An earlier upgrade to UOS 6.x probably started the Network app as a fresh install."
            netwarn "Leaving both untouched. The Network app will use $NET_DIR."
            netwarn "To replace it with the legacy data, set UNIFI_FORCE_LEGACY_MIGRATION=true and restart."
            netwarn "The current $NET_DIR is then renamed, not deleted."
            netwarn "To keep the current data and silence this warning: touch $NET_MARKER"
            return 0
        fi
        local aside
        aside="$NET_DIR.pre-migration-$(date +%Y%m%d%H%M%S)"
        netlog "Moving existing $NET_DIR aside to $aside"
        mv "$NET_DIR" "$aside" || netfail "could not move $NET_DIR aside"
    fi

    netlog "UOS 6.x keeps Network app data in $NET_DIR instead of $LEGACY_NET_DIR."
    netlog "Copying legacy data ($(du -sh "$LEGACY_NET_DIR/db" | cut -f1) database) to $NET_DIR"
    local staging="$NET_DIR.migrating" item name
    rm -rf "$staging"
    mkdir -p "$staging" || netfail "could not create $staging"
    for item in "$LEGACY_NET_DIR"/* "$LEGACY_NET_DIR"/.[!.]*; do
        [ -e "$item" ] || continue
        name="$(basename "$item")"
        case "$name" in
            backup|db.corrupt-*|lost+found) continue ;;
        esac
        netlog "  copying $name"
        cp -a "$item" "$staging/" || netfail "copy of $item failed; nothing was changed in $LEGACY_NET_DIR"
    done
    chown -R unifi:unifi "$staging" || netfail "could not chown $staging"
    mv "$staging" "$NET_DIR" || netfail "could not move $staging into place"
    touch "$NET_MARKER"
    netlog "Copy complete. On this boot the Network app converts the data to its new"
    netlog "format; this can take several minutes. Progress: $(dirname "$NET_DIR")/logs/migration.log"
    netlog "The legacy copy in $LEGACY_NET_DIR is untouched and can be removed once"
    netlog "the Network app is confirmed healthy."
}

# Keep Network autobackups on /var/lib/unifi/backup (the backups volume and
# the offsite backup job read from there).
link_network_backups() {
    [ "$NET_DIR" != "$LEGACY_NET_DIR" ] || return 0
    [ -d "$LEGACY_NET_DIR/backup" ] || return 0
    local dst="$NET_DIR/backup"
    [ ! -L "$dst" ] || return 0
    mkdir -p "$NET_DIR"
    chown unifi:unifi "$NET_DIR"
    if [ -d "$dst" ]; then
        netlog "Moving Network backups from $dst to $LEGACY_NET_DIR/backup"
        cp -a --update=none "$dst/." "$LEGACY_NET_DIR/backup/" || netfail "could not copy backups from $dst"
        rm -rf "$dst"
    fi
    ln -s "$LEGACY_NET_DIR/backup" "$dst"
    chown -h unifi:unifi "$dst"
    netlog "Linked $dst -> $LEGACY_NET_DIR/backup"
}

migrate_legacy_network_data
link_network_backups

# 6. Synology-specific systemd unit overrides (DSM cgroup quirks).
SYS_VENDOR="/sys/class/dmi/id/sys_vendor"
if { [ -f "$SYS_VENDOR" ] && grep -q Synology "$SYS_VENDOR"; } \
    || [ "${HARDWARE_PLATFORM:-}" = "synology" ]; then
    echo "Synology hardware detected, applying systemd overrides"

    mkdir -p /etc/systemd/system/postgresql@14-main.service.d
    cat > /etc/systemd/system/postgresql@14-main.service.d/override.conf <<EOF
[Service]
PIDFile=
EOF

    mkdir -p /etc/systemd/system/rabbitmq-server.service.d
    cat > /etc/systemd/system/rabbitmq-server.service.d/override.conf <<EOF
[Service]
Type=simple
EOF

    mkdir -p /etc/systemd/system/ulp-go.service.d
    cat > /etc/systemd/system/ulp-go.service.d/override.conf <<EOF
[Service]
Type=simple
EOF
fi

# 7. Redirect Go-service logs to stdout so `kubectl logs` / docker logs see them.
# These services read their settings from /data/<svc>/ws/config.props and default
# to logging into per-service files inside the container, which are invisible to
# standard log aggregation. We append the log-redirect properties idempotently:
# if the file already has `log.std=true` we leave it alone, so user customizations
# survive container restarts.
ensure_log_redirect() {
    local cfg="$1"
    local dir
    dir="$(dirname "$cfg")"
    mkdir -p "$dir"
    if [ -f "$cfg" ] && grep -qE '^[[:space:]]*log\.std[[:space:]]*=[[:space:]]*true' "$cfg"; then
        return 0
    fi
    {
        echo ""
        echo "# Added by uos-entrypoint: redirect logs to stdout for container log aggregation"
        echo "log.std = true"
        echo "log.redirect_std_output = false"
        echo "log.std_to_file.enable = false"
    } >> "$cfg"
}

for svc in ulp-go ucs-agent unifi-directory uid-agent unifi-credential-server \
           ucs-user-assets unifi-identity-update; do
    ensure_log_redirect "$DATA_DIR/$svc/ws/config.props"
done

# 8. Optional: pin system_ip in unifi network properties.
UNIFI_SYSTEM_PROPERTIES="$NET_DIR/system.properties"
if [ -n "${UOS_SYSTEM_IP:-}" ]; then
    echo "Setting system_ip=$UOS_SYSTEM_IP in $UNIFI_SYSTEM_PROPERTIES"
    if [ ! -d "$NET_DIR" ]; then
        mkdir -p "$NET_DIR"
        chown unifi:unifi "$NET_DIR"
    fi
    if [ -f "$UNIFI_SYSTEM_PROPERTIES" ] && grep -q '^system_ip=' "$UNIFI_SYSTEM_PROPERTIES"; then
        sed -i "s|^system_ip=.*|system_ip=$UOS_SYSTEM_IP|" "$UNIFI_SYSTEM_PROPERTIES"
    else
        echo "system_ip=$UOS_SYSTEM_IP" >> "$UNIFI_SYSTEM_PROPERTIES"
    fi
    chown unifi:unifi "$UNIFI_SYSTEM_PROPERTIES"
fi

exec /sbin/init
