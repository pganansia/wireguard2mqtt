# wireguard2mqtt

Alpine-based docker to push the status of WireGuard peers to a MQTT server,
with Home Assistant MQTT discovery.

For each peer of a WireGuard interface, the container publishes whether it is
connected, the date of its latest handshake, its remote endpoint and the amount
of data exchanged. Home Assistant automatically creates a **WireGuard wg0**
device with one connectivity sensor per peer.

## How it works

WireGuard has no notion of a permanent connection: a peer is considered
connected when its latest handshake is more recent than `OFFLINE_AFTER`
seconds (WireGuard renews the handshake every 2 minutes while traffic flows).

Only the `wg show` commands that never print secret keys are used:
`latest-handshakes`, `endpoints`, `transfer` and `allowed-ips`.

## Requirements

The WireGuard interface is managed by the host kernel. To read its status,
the container needs:

- `network_mode: host`, to see the host network interfaces (the MQTT broker
  running on the same host is then reachable on `127.0.0.1`);
- the `NET_ADMIN` capability, required by WireGuard to query an interface.

These settings give the container access to the host network configuration,
including the WireGuard private key. The recommended compose file below drops
every other capability and makes the container read-only.

## Environment Variables

    WG_INTERFACE (Default 'wg0')
    WG_CLIENTS (Default '' -> peers named after their tunnel IP)
               Format: 'IP=Name,IP=Name', for instance '10.192.1.2=Phone,10.192.1.3=Laptop'
    INTERVAL (Default '60' -> status read and published every 60 seconds)
    OFFLINE_AFTER (Default '180' -> peer offline after 3 minutes without handshake)
    MQTT_HOST (Default 'localhost')
    MQTT_PORT (Default '1883')
    MQTT_ID (Default 'wireguard2mqtt')
    MQTT_TOPIC (Default 'wireguard')
    MQTT_OPTIONS (Default '-r')
    MQTT_USER (Default '' -> no authentication)
    MQTT_PASS (Default '')
    HA_DISCOVERY (Default 'true')
    HA_DISCOVERY_PREFIX (Default 'homeassistant')
    DISCOVERY_REFRESH (Default '3600' -> discovery messages published again every hour)
    TZ (Default 'Europe/Paris')

The MQTT credentials are written at startup into the `mosquitto_pub` options
file, readable by root only, so that they do not appear in the process list.
For this reason, `MQTT_USER` and `MQTT_PASS` must not contain spaces.

## MQTT topics

Peers are identified by their tunnel IP: `10.192.1.2` becomes `peer_10_192_1_2`.
All topics are published under `MQTT_TOPIC` (default `wireguard`):

    <peer>/state             'ON' (connected) or 'OFF'
    <peer>/latest_handshake  date of the latest handshake (ISO 8601, UTC)
    <peer>/attributes        JSON: tunnel_ip, endpoint, latest_handshake,
                             received_bytes, sent_bytes
    connected                number of connected peers
    status                   'ok' or 'error'
    error                    error message ('' when the last cycle succeeded)
    last_run                 date of the last cycle

## Home Assistant

With `HA_DISCOVERY=true`, the following entities are created automatically
in a **WireGuard &lt;interface&gt;** device:

- one connectivity binary sensor per peer, with the attributes above;
- one timestamp sensor per peer for the latest handshake;
- one sensor with the number of connected peers.

The connectivity sensors become `unavailable` when no status has been received
for 5 intervals, for instance when the container is stopped.

## Health check

The container is healthy while the publishing cycles succeed. Status changes
(peer connected or disconnected) are written to the container log
(`docker logs wireguard2mqtt`).

## Examples

#### docker-compose.yml

```
services:
  wireguard2mqtt:
    image: pganansia/wireguard2mqtt:latest
    container_name: wireguard2mqtt
    hostname: wireguard2mqtt
    network_mode: host
    cap_drop:
      - ALL
    cap_add:
      - NET_ADMIN
    security_opt:
      - no-new-privileges:true
    read_only: true
    tmpfs:
      - /run
    environment:
      - WG_INTERFACE=wg0
      - WG_CLIENTS=10.192.1.2=Phone,10.192.1.3=Laptop
      - INTERVAL=60
      - OFFLINE_AFTER=180
      - MQTT_HOST=${MQTT_HOST}
      - MQTT_USER=${MQTT_USER}
      - MQTT_PASS=${MQTT_PASS}
      - MQTT_ID=wireguard2mqtt
      - MQTT_TOPIC=wireguard
      - MQTT_OPTIONS=-r
    restart: unless-stopped
```

with a `.env` file next to `docker-compose.yml`:

```
MQTT_HOST=127.0.0.1
MQTT_USER=user_mqtt
MQTT_PASS=password_mqtt
```

#### docker

```
docker run -d --network host --cap-drop ALL --cap-add NET_ADMIN \
  --env-file ./env.list pganansia/wireguard2mqtt:latest
```

with env.list

```
WG_INTERFACE=wg0
WG_CLIENTS=10.192.1.2=Phone,10.192.1.3=Laptop
MQTT_HOST=127.0.0.1
MQTT_USER=user_mqtt
MQTT_PASS=password_mqtt
```

## Releasing a new version

1. Merge the changes into `main` (the `CI` workflow must succeed).
2. Create a GitHub release with a tag in the `vX.Y.Z` format (for instance `v1.0.0`).
3. The `Release` workflow builds the image for `linux/amd64`, `linux/arm64` and
   `linux/arm/v7`, pushes it to Docker Hub and GitHub Container Registry with
   the tags `X.Y.Z`, `X.Y` and `latest`, and signs it.
