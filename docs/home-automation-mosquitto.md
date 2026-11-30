# Home automation: first Mosquitto release

Status: local release candidate only. Do not push to `main`, sync Applications, change Vault, or run a cluster test that creates resources without explicit approval. The existing Vault is live and requires manual unseal after a restart; do not reinitialize it. Vault and HA backups remain deferred, so no recoverability claim is made.

## Dependency and permission boundaries

`vault-native` hosts Vault over internal HTTPS. `vault` and `vault-dns` keep their current namespace restrictions and policies. `vault-home-automation` is a new proposed `ClusterSecretStore` usable only from `home-automation`. ESO requests a `vault`-audience JWT for `external-secrets/vault-home-automation-mosquitto`; the broker does not mount a Kubernetes token. The existing Vault server performs TokenReview, so the new identity requires no reviewer binding. Only the public CA ConfigMap `external-secrets/vault-ca` is reused.

The policy in `vault/policies/eso-home-automation-mosquitto.hcl` permits reads of exactly two KV v2 records and only lookup/revocation on the role's own token. It cannot read Zigbee network material, list KV paths or mutate secrets. Zigbee2MQTT later gets a separate store, service account and role that can read the Zigbee2MQTT password and its own configuration, not the Home Assistant password. These policies isolate Vault identities; they do not isolate mutually untrusted users who can create Pods or ExternalSecrets in `home-automation`. Restrict those Kubernetes permissions to trusted operators.

## Owner-only Vault preparation

Use an authenticated administrative Vault session over verified TLS to `https://vault.srv.home.lan`, with the trusted public CA. Do not disable verification, share tokens/values, or enable shell tracing. Confirm the proposed policy and role names are unused before writing; stop and inspect if either already exists. Do not change the mounted auth method, its reviewer configuration, or any existing role.

From the `homelab` checkout, after approval, the owner creates the policy and bound Kubernetes-auth role (two Vault mutations):

```bash
vault policy write eso-home-automation-mosquitto vault/policies/eso-home-automation-mosquitto.hcl
```

```bash
vault write auth/kubernetes/role/eso-home-automation-mosquitto \
  bound_service_account_names=vault-home-automation-mosquitto \
  bound_service_account_namespaces=external-secrets \
  audience=vault token_policies=eso-home-automation-mosquitto \
  token_type=service token_ttl=15m token_max_ttl=30m token_no_default_policy=true
```

Create only the two records below. CAS 0 refuses to overwrite any existing record. A pipe carries the newly generated value directly to Vault's stdin, without command-line arguments or a temporary plaintext file. In a Bash subshell with `pipefail` enabled:

```bash
(
  set -euo pipefail
  openssl rand -hex 24 | tr -d '\n' | vault kv put -mount=secret -cas=0 \
    home-automation/mosquitto homeassistant-password=-
  openssl rand -hex 24 | tr -d '\n' | vault kv put -mount=secret -cas=0 \
    home-automation/mqtt-zigbee2mqtt zigbee2mqtt-password=-
)
```

If the first write succeeds and the second fails, do not overwrite or rerun the first; retry only the missing record after resolving the failure. Report only success or the redacted error. Store any owner-held recovery copies outside the cluster and Vault. The deployment checks property presence and password format without logging the values.

## Release and verification

1. Review the manifests and the official `eclipse-mosquitto:2.1.4-alpine` image pinned to its Linux amd64 digest ([upstream release notes](https://mosquitto.org/blog/2026/11/version-2-1-3-released/)). The first deployment starts on the 2.1 series before an existing PVC needs migration. It uses the official password-file and ACL-file plugins rather than the deprecated standalone directives. The new ESO store and identity rendered with ESO 0.20.4; both Kustomize apps render locally. The approved root chart render confirms `home-automation` uses the same automated sync, pruning and self-healing as the existing groups. Its optional `applicationLabels` map is rendered on the generated Applications in `argocd`, for the future notification selector `appset=home-automation`. It does not label workloads or affect synchronization. No IoT DNS or VLAN changes belong to this release.
2. **Push 1 — foundations only.** After Vault preparation and explicit approval, publish the ApplicationSet, dedicated ESO store/identity and `home-automation-policies` directory. Do not include the `mosquitto` directory in this commit. `root` and `external-secrets` auto-sync, and `home-automation-policies` creates the destination namespace and installs default-deny ingress/egress plus DNS. Wait for the new store to report `Ready=True`, confirm the two incumbent stores and their three ExternalSecrets remain Ready, and require `home-automation-policies` to be `Synced/Healthy` with both policies present. Confirm there is no Mosquitto Application yet.
3. **Push 2 — broker.** Only after those checks pass, get separate approval to publish the `mosquitto` directory. An optional server dry-run needs separate CLI approval and the namespace must exist first. Argo CD generates and auto-syncs the broker Application. Require `ExternalSecret/mosquitto-users` Ready, the `mosquitto-data` PVC Bound on `longhorn-retain`, its Longhorn volume healthy with one replica on each worker, Deployment Available and a ready endpoint. Check broker logs for startup and absence of ownership/permission errors; do not retrieve Kubernetes Secret contents. Kubelet probes normally do not require opening a LAN CIDR. If probes fail, diagnose the socket, listener and mounted volumes before changing any NetworkPolicy.
4. `bash tests/mosquitto-smoke.sh` passed locally with the exact pinned image in rootless Podman (`--network none`): malformed credentials rejected, hashes mode 0600, anonymous and bad-password logins rejected, allowed cross-client traffic, denied out-of-ACL publish, and a retained message surviving a restart. This does not test Vault, Kubernetes admission or network policy enforcement. For live MQTT, use approved short-lived clients (or the later HA and Zigbee2MQTT pods) with matching network permissions and narrowly mounted credentials. Do not put passwords into pod specs or `kubectl exec` arguments. A live publish or creation of a test pod needs approval. Do not relax the broker's policy just to smoke-test it.

## Operations

- Single broker and `Recreate`, with an explicit `ReadWriteOnce` claim on `longhorn-retain`. The pod can run only on the two Longhorn workers. After a successful detach and reattach it can recover on the other worker; this is not uninterrupted broker availability. Two replicas on the same Proxmox host do not protect against host or pool loss and are not a backup. `Retain` preserves the volume when the claim is deleted, but recovery may require manual work. Argo also requires confirmation before pruning/deleting this PVC. Never delete the PVC as a rollback; namespace deletion bypasses Argo resource protections.
- MQTT is authenticated but not TLS-encrypted; it is ClusterIP-only with ingress restricted to HA/Zigbee2MQTT pods in the same namespace. Do not expose it on the LAN. The two users intentionally retain the agreed access to `homeassistant/#` and `zigbee2mqtt/#` only.
- Plaintext is mounted only by `prepare-auth`. `mosquitto_passwd` needs writable `/tmp`, so the init container gets a private memory-backed scratch volume that the broker never mounts. The broker reads the generated 0600 files under `/etc/mosquitto` on a separate memory-backed volume; persistence at `/var/lib/mosquitto` lives on the PVC. After an approved rotation, wait for ESO to sync and arrange a controlled broker pod replacement and corresponding client updates; refreshing the Secret alone does not rebuild the hash. A running broker can keep its existing credentials during a Vault outage, but Vault must be unsealed before diagnosing stalled refreshes.
- Roll back broker config via a reviewed revert and separately approved push; Argo CD auto-syncs the revert. Preserve the PVC. Do not remove the new store while any consumer still uses it. No rollback step touches the two incumbent stores.
