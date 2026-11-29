#!/bin/bash
set -euo pipefail

# The Podman installer generates and passes a persistent console UUID. Do the
# same on first boot so Compose users do not have to manufacture one.
if [[ ! -s /data/uos_uuid && -z "${UOS_UUID:-}" ]]; then
    UOS_UUID="$(cat /proc/sys/kernel/random/uuid)"
    # UniFi expects a version-5 UUID.
    UOS_UUID="${UOS_UUID:0:14}5${UOS_UUID:15}"
    export UOS_UUID
fi

# Bind-mounted directories are initially root-owned. Ensure the bundled
# database and Network application can initialize their data directories.
mkdir -p /var/lib/unifi /var/lib/mongodb /etc/rabbitmq/ssl
chown unifi:unifi /var/lib/unifi
chown mongodb:mongodb /var/lib/mongodb
chown rabbitmq:rabbitmq /etc/rabbitmq/ssl

# A bind mount over /var/log hides the empty, correctly-owned directories
# supplied by the image, so recreate the ones required during early boot.
install -d -o nginx -g nginx -m 0755 /var/log/nginx
install -d -o mongodb -g mongodb -m 0755 /var/log/mongodb
install -d -o rabbitmq -g rabbitmq -m 0755 /var/log/rabbitmq

# UniFi OS Server 6 moved the Network application's data directory from
# /var/lib/unifi to /data/unifi/data; the image's /usr/lib/unifi/data symlink
# names the active location. /var/lib/unifi still holds env-overrides.
legacy_network_data=/var/lib/unifi
network_data="$(readlink /usr/lib/unifi/data || true)"
network_data="${network_data:-$legacy_network_data}"

# Neither Ubiquiti's entrypoint nor its Network package copies a pre-6
# database to the new location, so Network would otherwise start empty. Copy it
# once, leaving the original in place. A failed copy stops startup rather than
# booting without the existing configuration, and is retried on the next start.
if [[ "$network_data" != "$legacy_network_data" \
      && -f "$legacy_network_data/db/version" \
      && ! -e "$network_data/db" ]]; then
    echo "Copying UniFi Network data from $legacy_network_data to $network_data" >&2
    staging="$network_data.migrating"
    rm -rf "$staging"
    install -d -m 0755 "$(dirname "$network_data")"
    cp -a "$legacy_network_data/." "$staging"
    if [[ -e "$network_data" ]]; then
        mv "$network_data" "$network_data.pre-migration.$(date +%Y%m%d%H%M%S)"
    fi
    mv "$staging" "$network_data"
    echo "UniFi Network data copied; $legacy_network_data can be removed once the upgrade is verified" >&2
fi

# Ubiquiti's 6.0 entrypoint migrates pre-6 data to Debian trixie and expects
# its official installer to stage this updater first. Without it the migration
# never completes and is retried on every start.
bundled_updater=/usr/local/lib/unifi-os-server/uof-updater
if [[ -x "$bundled_updater" && ! -e /persistent/.migrated60 ]]; then
    previous_major="$(cut -d. -f3 /persistent/.config/version 2>/dev/null || true)"
    previous_major="${previous_major#v}"
    if [[ "$previous_major" =~ ^[0-9]+$ ]] && (( previous_major < 6 )); then
        install -D -m 0755 "$bundled_updater" /persistent/migrate60/uof-updater
    fi
fi

# The embedded entrypoint does not apply this Docker-friendly setting itself.
# It controls the inform address advertised to adopted devices.
if [[ -n "${UOS_SYSTEM_IP:-}" ]]; then
    case "$UOS_SYSTEM_IP" in
        *$'\n'*|*$'\r'*|*'|'*|*'&'*)
            echo "UOS_SYSTEM_IP contains an unsupported character" >&2
            exit 1
            ;;
    esac

    if [[ ! -d "$network_data" ]]; then
        install -d -m 0755 "$(dirname "$network_data")"
        install -d -o unifi -g unifi -m 0750 "$network_data"
    fi
    properties="$network_data/system.properties"
    if [[ -f "$properties" ]] && grep -q '^system_ip=' "$properties"; then
        sed -i "s|^system_ip=.*|system_ip=${UOS_SYSTEM_IP}|" "$properties"
    else
        printf 'system_ip=%s\n' "$UOS_SYSTEM_IP" >> "$properties"
    fi
    chown unifi:unifi "$properties"
fi

exec /root/uos-entrypoint.sh
