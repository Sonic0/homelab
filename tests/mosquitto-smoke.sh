#!/usr/bin/env bash
# Test the rendered broker image with disposable credentials and no network access.
set -euo pipefail
trap 'printf "ERROR: Mosquitto smoke test failed at line %s\n" "$LINENO" >&2' ERR

app_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../cluster/home-automation/mosquitto" && pwd)"
image="$(kustomize build "$app_dir" | ruby -ryaml -e '
  deployment = YAML.load_stream(STDIN.read).find { |resource| resource["kind"] == "Deployment" }
  puts deployment.fetch("spec").fetch("template").fetch("spec").fetch("containers").first.fetch("image")
')"
if [[ $(podman info --format '{{.Host.Security.Rootless}}') != true ]]; then
    echo 'ERROR: rootless Podman is required' >&2
    exit 1
fi
work_dir=$(mktemp -d)
broker_id=''
stop_broker() {
    local pid
    pid=$(podman inspect --format '{{.State.Pid}}' "$broker_id")
    if [[ $pid == 0 ]]; then return 0; fi
    # The host's AppArmor profile can reject signals from the rootless runtime.
    # Signal only this container's verified process, without changing confinement.
    python3 - "$pid" <<'PY'
import os
import signal
import sys
from pathlib import Path

pid = int(sys.argv[1])
fd = os.pidfd_open(pid)
try:
    proc = Path(f"/proc/{pid}")
    if proc.stat().st_uid != os.getuid() or (proc / "comm").read_text().strip() != "mosquitto":
        raise SystemExit("Unexpected owner or command for test broker PID")
    signal.pidfd_send_signal(fd, signal.SIGTERM)
finally:
    os.close(fd)
PY
    [[ $(timeout 10 podman wait "$broker_id") == 0 ]]
}
cleanup() {
    if [[ -n $broker_id ]]; then
        stop_broker && podman rm "$broker_id" >/dev/null || echo 'WARN: could not remove test container' >&2
    fi
    rm -rf -- "$work_dir"
}
trap cleanup EXIT
mkdir "$work_dir"/{auth,data,plain,scratch}
ha_password=$(printf 'a%.0s' {1..48})
z2m_password=$(printf 'b%.0s' {1..48})

# The test only uses the exact release image, which must already be pulled locally.
run_image() {
    podman run --pull=never --network none --read-only --read-only-tmpfs=false \
        --userns keep-id:uid=1883,gid=1883 --user 1883:1883 --cap-drop ALL --security-opt=no-new-privileges \
        --volume "$work_dir/data:/var/lib/mosquitto:rw" "$@"
}

prepare_auth() {
    run_image --rm --volume "$app_dir/config:/mosquitto/config:ro" --volume "$work_dir/auth:/etc/mosquitto:rw" \
        --volume "$work_dir/plain:/mosquitto/plain:ro" --volume "$work_dir/scratch:/tmp:rw" \
        --entrypoint /bin/sh "$image" /mosquitto/config/prepare-auth.sh
}

printf 'invalid' > "$work_dir/plain/homeassistant"
printf '%s' "$z2m_password" > "$work_dir/plain/zigbee2mqtt"
if prepare_auth; then
    echo 'ERROR: malformed credential accepted' >&2
    exit 1
fi
test ! -e "$work_dir/auth/passwd"
printf '%s' "$ha_password" > "$work_dir/plain/homeassistant"
prepare_auth
test "$(stat -c '%a' "$work_dir/auth/passwd")" = 600
if grep -Fq -e "$ha_password" -e "$z2m_password" "$work_dir/auth/passwd"; then
    echo 'ERROR: cleartext at the final password-file path' >&2
    exit 1
fi
echo 'INFO: malformed credential rejected; valid credentials hashed with mode 0600'

broker_id=$(run_image --detach --volume "$work_dir/auth:/etc/mosquitto:ro" \
    "$image" /usr/sbin/mosquitto -c /etc/mosquitto/mosquitto.conf)
wait_for_broker() {
    for ((attempt=1; attempt<=5; attempt++)); do
        if podman exec "$broker_id" timeout 2 mosquitto_pub -h 127.0.0.1 -u homeassistant -P "$ha_password" \
            -t homeassistant/selftest -m startup -q 1 >/dev/null 2>&1; then
            return
        fi
        sleep 1
    done
    podman logs "$broker_id" >&2
    return 1
}
wait_for_broker
# The variables in the script below are expanded by the container's shell.
# shellcheck disable=SC2016
podman exec --env "HA=$ha_password" --env "Z2M=$z2m_password" "$broker_id" /bin/sh -eu -c '
    set -o pipefail
    test ! -e /mosquitto/plain
    for test_case in anonymous bad-password; do
        case "$test_case" in
            anonymous) set -- ;;
            bad-password) set -- -u homeassistant -P not-the-password ;;
        esac
        if output=$(timeout 2 mosquitto_pub -h 127.0.0.1 -V mqttv5 -q 1 "$@" -t homeassistant/selftest -m no 2>&1); then
            exit 1
        fi
        printf "%s\n" "$output" | grep -qi -E "not autho(u)?rized|bad user name or password"
        printf "INFO: rejected %s\n" "$test_case"
    done
    timeout 2 mosquitto_pub -h 127.0.0.1 -u zigbee2mqtt -P "$Z2M" -t zigbee2mqtt/selftest -m ok -q 1 -r
    test "$(mosquitto_sub -h 127.0.0.1 -u homeassistant -P "$HA" -t zigbee2mqtt/selftest -C 1 -W 2)" = ok
    output=$(timeout 2 mosquitto_pub -h 127.0.0.1 -V mqttv5 -u zigbee2mqtt -P "$Z2M" -t other/selftest -m no -q 1 2>&1) || :
    printf "%s\n" "$output" | grep -qi -E "not autho(u)?rized"
    echo "INFO: allowed cross-client topic; denied out-of-ACL topic"
'
stop_broker
test -s "$work_dir/data/mosquitto.db"
podman start "$broker_id" >/dev/null
wait_for_broker
test "$(podman exec "$broker_id" mosquitto_sub -h 127.0.0.1 -u homeassistant -P "$ha_password" \
    -t zigbee2mqtt/selftest -C 1 -W 2)" = ok
echo 'INFO: retained message survived broker restart'
