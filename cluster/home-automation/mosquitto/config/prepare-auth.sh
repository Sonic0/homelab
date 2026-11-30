#!/bin/sh
# Input: two 48-character lowercase hex passwords in /mosquitto/plain.
# Output: runtime configuration, ACL and hashed credentials in /etc/mosquitto.
set -eu
umask 077

[ -w /var/lib/mosquitto ] || { echo 'ERROR: Mosquitto data directory is not writable' >&2; exit 1; }
work_dir=$(mktemp -d /tmp/mosquitto-auth.XXXXXXXX)
trap 'rm -rf "$work_dir"' EXIT

for user in homeassistant zigbee2mqtt; do
    password_file="/mosquitto/plain/$user"
    if [ ! -r "$password_file" ]; then
        printf 'ERROR: missing MQTT password for %s\n' "$user" >&2
        exit 1
    fi
    password=$(cat "$password_file")
    case "$password" in
        ''|*[!0123456789abcdef]*)
            printf 'ERROR: invalid MQTT password for %s\n' "$user" >&2
            exit 1
            ;;
    esac
    if [ "${#password}" -ne 48 ]; then
        printf 'ERROR: invalid MQTT password length for %s\n' "$user" >&2
        exit 1
    fi
    printf '%s:%s\n' "$user" "$password" >> "$work_dir/passwd"
done
unset password

mosquitto_passwd -U "$work_dir/passwd"
install -m 0600 "$work_dir/passwd" /etc/mosquitto/passwd
install -m 0600 /mosquitto/config/acl /etc/mosquitto/acl
install -m 0600 /mosquitto/config/mosquitto.conf /etc/mosquitto/mosquitto.conf
