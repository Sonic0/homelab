# The bridge can read its own network settings and broker password, not HA's.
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
