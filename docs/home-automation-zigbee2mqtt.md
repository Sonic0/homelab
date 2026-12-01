# Home automation: first Zigbee2MQTT release

Status: local candidate. The owner selected channel 25. Dongle-M in Zigbee NCP 9.1.0 mode accepts TCP on `192.168.50.15:6638` from both Longhorn workers. This does not yet verify the Ember handshake, Zigbee network, or Zigbee2MQTT NetworkPolicy. Do not push without separate explicit approval for each release.

## Why these settings

- Channel 25 is the initial unmeasured choice. Check `last_seen`, regular reports and link quality for each sensor after pairing. Do not downgrade NCP just for the unavailable energy scan or change the Zigbee channel on an established network without planning for re-pairing.
- The coordinator uses a router-reserved IP, not CoreDNS forwarding. Use the existing Mosquitto Service name for MQTT. The bridge's egress to the unauthenticated serial port is limited to the single Dongle-M IP. Its web UI is available only through Traefik with TLS and a separate token; the chart's LoadBalancer and privileged options are disabled. The Kustomize patch replaces the capabilities map because Helm restores the chart's default `SYS_ADMIN` after values coalescing.
- Keep chart `2.14.2` pinned so the manifest templates stay predictable. The bridge and its init use the official mutable image tag `2.14` with `imagePullPolicy: Always`: each container launch resolves the current patch in the 2.14 series, but a registry update does not trigger a restart or an Argo CD sync. Restarts require registry access; a rollback needs the previous tested patch or digest explicitly.
- The chart renders configuration version 3 and its yq init writes back to one of its input files. Disable that generator. A small non-root init writes Git's native v5 configuration atomically on startup; leave the Zigbee database, backup, `devices.yaml` and `groups.yaml` alone. Edit managed settings in Git rather than in the UI.
- The bridge has a separate ESO identity and reads only its own settings and the existing Zigbee2MQTT MQTT password. It cannot read Home Assistant's password. Do not recreate or rotate the existing broker password for this rollout.

## Owner-only Vault setup

Use an already authenticated administrative Vault session over verified TLS. Do not enable tracing or share tokens or secret output. The commands below create one policy, one role and one KV record; check that those names are unused and stop if a conflicting policy or role exists. Existing policies and roles are unchanged.

```bash
vault policy write eso-home-automation-zigbee2mqtt - <<'EOF'
path "secret/data/home-automation/zigbee2mqtt" {
  capabilities = ["read"]
}
path "secret/data/home-automation/mqtt-zigbee2mqtt" {
  capabilities = ["read"]
}
path "auth/token/lookup-self" {
  capabilities = ["read"]
}
path "auth/token/revoke-self" {
  capabilities = ["update"]
}
EOF
```

```bash
vault write auth/kubernetes/role/eso-home-automation-zigbee2mqtt \
  bound_service_account_names=vault-home-automation-zigbee2mqtt \
  bound_service_account_namespaces=external-secrets \
  audience=vault token_policies=eso-home-automation-zigbee2mqtt \
  token_type=service token_ttl=15m token_max_ttl=30m token_no_default_policy=true
```

Run the next block where both Python 3 and the authenticated Vault CLI are available. The keys travel via a pipe, with no secret values in command arguments or stdout. CAS 0 prevents overwriting an existing record. `network-key` is text containing a JSON array of 16 bytes, not a quoted array in the generated `secret.yaml`.

```bash
(
  set -euo pipefail
  python3 -c 'import json,secrets; print(json.dumps({"network-key": json.dumps(list(secrets.token_bytes(16))), "frontend-auth-token": secrets.token_hex(24)}))' |
    vault kv put -mount=secret -cas=0 home-automation/zigbee2mqtt @/dev/stdin
)
```

If only the Vault UI is available, create the same single record on mount `secret` using locally generated values in a trusted password manager. Preserve the network key in the password manager outside Vault; a new key requires re-pairing. Report only success or a redacted error.

## Release checks

1. The owner did not find the coordinator whitelist setting; its state is unverified, not confirmed disabled. Both workers already reach TCP/6638. Do not widen routing, disable any filters or change radio firmware. If the whitelist is later enabled, allow only the effective source addresses observed for both workers; do not assume their Kubernetes node IPs are what the coordinator sees.
2. Strict YAML validation passed. The current `2.14` image resolves to `2.14.3`; the exact resolved image seeded the native v5 configuration twice offline as UID 1000, preserved a fixture device file and accepted the channel and all three references with disposable values. The approved Helm and Kustomize renders passed for the store and bridge. The final bridge render uses the `2.14` tag, non-root security contexts without added capabilities, ClusterIP, TLS, Longhorn and the hashed v5 config. **First push**: only the store, policy and runbook. Wait for `vault-home-automation-zigbee2mqtt` `Ready=True`; ensure the incumbent stores and Mosquitto remain healthy.
3. **Second push**, separately approved: the bridge directory only. Check `ExternalSecret/zigbee2mqtt-secret` Ready, `data-volume-zigbee2mqtt-0` on `longhorn-retain` Bound with two healthy replicas, and the StatefulSet available. Confirm that Zigbee2MQTT reports a coordinator handshake, MQTT connection and startup; do not print secret or runtime config contents. Open `https://z2m.srv.home.lan` using the local CA and verify that the frontend requires a token.
4. Check that the selected channel and PAN IDs persist across a controlled restart before pairing. Do not force a restart without approval. Secret values are mounted via `subPath`; a Secret refresh does not update the broker password or keys in a running pod, so coordinate rotations and pod replacements. Do not rotate the Zigbee key routinely.
