# Only the broker's two MQTT credentials. No metadata, list, or write access.
path "secret/data/home-automation/mosquitto" {
  capabilities = ["read"]
}

path "secret/data/home-automation/mqtt-zigbee2mqtt" {
  capabilities = ["read"]
}

# ESO v0.20.4 checks and revokes its own token. Do not attach Vault's default policy.
path "auth/token/lookup-self" {
  capabilities = ["read"]
}

path "auth/token/revoke-self" {
  capabilities = ["update"]
}
