#!/bin/bash
##################################################################
# wireguard2mqtt : publie l'état des clients (peers) d'un tunnel
# WireGuard sur un broker MQTT, avec la découverte automatique
# de Home Assistant.
#
# Seules les commandes « wg show » qui n'affichent aucune clé
# secrète sont utilisées (allowed-ips, latest-handshakes,
# endpoints, transfer).
##################################################################
set -o pipefail

##################################################################
# Variables d'environnement et valeurs par défaut
##################################################################
WG_INTERFACE="${WG_INTERFACE:-wg0}"
# Noms des clients : "IP=Nom,IP=Nom" (adresse du client dans le tunnel)
WG_CLIENTS="${WG_CLIENTS:-}"
# Intervalle entre deux lectures (secondes)
INTERVAL="${INTERVAL:-60}"
# Délai sans poignée de main avant de considérer un client déconnecté
OFFLINE_AFTER="${OFFLINE_AFTER:-180}"
MQTT_HOST="${MQTT_HOST:-localhost}"
MQTT_PORT="${MQTT_PORT:-1883}"
MQTT_ID="${MQTT_ID:-wireguard2mqtt}"
MQTT_TOPIC="${MQTT_TOPIC:-wireguard}"
MQTT_OPTIONS="${MQTT_OPTIONS:--r}"
HA_DISCOVERY="${HA_DISCOVERY:-true}"
HA_DISCOVERY_PREFIX="${HA_DISCOVERY_PREFIX:-homeassistant}"
# Republication périodique de la découverte (secondes)
DISCOVERY_REFRESH="${DISCOVERY_REFRESH:-3600}"
HEARTBEAT="${HEARTBEAT:-/run/wireguard2mqtt/heartbeat}"

# Valeurs numériques invalides -> valeurs par défaut
[[ "${INTERVAL}" =~ ^[1-9][0-9]*$ ]] || INTERVAL=60
[[ "${OFFLINE_AFTER}" =~ ^[1-9][0-9]*$ ]] || OFFLINE_AFTER=180
[[ "${DISCOVERY_REFRESH}" =~ ^[1-9][0-9]*$ ]] || DISCOVERY_REFRESH=3600
# Les capteurs deviennent « indisponibles » si le conteneur ne publie plus
EXPIRE_AFTER=$(( INTERVAL * 5 ))

log() {
    echo "$(date -Iseconds) $*"
}

##################################################################
# Contrôle de santé (HEALTHCHECK du Dockerfile) : le conteneur est
# sain si le dernier cycle réussi date de moins de 3 intervalles
##################################################################
if [[ "${1:-}" == "--healthcheck" ]]; then
    [[ -f "${HEARTBEAT}" ]] || exit 1
    last="$(cat "${HEARTBEAT}")"
    [[ "${last}" =~ ^[0-9]+$ ]] || exit 1
    (( $(date +%s) - last < 3 * INTERVAL + 30 ))
    exit $?
fi

##################################################################
# Publication MQTT : publish <topic> <message> [options en plus]
# Hôte, port et identifiants sont lus par mosquitto_pub dans son
# fichier d'options, préparé par entrypoint.sh : le mot de passe
# n'apparaît pas dans la liste des processus.
##################################################################
publish() {
    local args=(-i "${MQTT_ID}" -t "$1" -m "$2")
    # MQTT_OPTIONS est volontairement découpé en plusieurs options (ex. "-r -q 1")
    # shellcheck disable=SC2206
    args+=(${MQTT_OPTIONS})
    args+=("${@:3}")
    if ! mosquitto_pub "${args[@]}"; then
        log "MQTT publish failed for topic $1"
        return 1
    fi
}

report_error() {
    log "Error: $1"
    publish "${MQTT_TOPIC}/status" "error"
    publish "${MQTT_TOPIC}/error" "$1"
}

##################################################################
# Noms des clients, à partir de WG_CLIENTS
##################################################################
declare -A CLIENT_NAMES=()
IFS=',' read -r -a entries <<< "${WG_CLIENTS}"
for entry in "${entries[@]}"; do
    entry="${entry#"${entry%%[![:space:]]*}"}"
    entry="${entry%"${entry##*[![:space:]]}"}"
    [[ "${entry}" == *=* ]] || continue
    CLIENT_NAMES["${entry%%=*}"]="${entry#*=}"
done

##################################################################
# Découverte automatique Home Assistant
##################################################################
DEVICE="$(jq -nc --arg id "wireguard2mqtt_${WG_INTERFACE}" --arg name "WireGuard ${WG_INTERFACE}" \
    '{identifiers: [$id], name: $name, manufacturer: "WireGuard", model: "wireguard2mqtt"}')"
declare -A DISCOVERED=()
LAST_DISCOVERY=0

publish_discovery_global() {
    local uid="wireguard2mqtt_${WG_INTERFACE}_connected"
    publish "${HA_DISCOVERY_PREFIX}/sensor/${uid}/config" "$(jq -nc \
        --arg uid "${uid}" --arg topic "${MQTT_TOPIC}" --argjson dev "${DEVICE}" \
        '{name: "Connected peers", unique_id: $uid, state_topic: ($topic + "/connected"),
          state_class: "measurement", icon: "mdi:vpn", device: $dev}')" -r
}

# publish_discovery_peer <id> <nom>
publish_discovery_peer() {
    local uid="wireguard2mqtt_${WG_INTERFACE}_$1"
    local base="${MQTT_TOPIC}/$1"
    publish "${HA_DISCOVERY_PREFIX}/binary_sensor/${uid}/config" "$(jq -nc \
        --arg name "$2" --arg uid "${uid}" --arg base "${base}" \
        --argjson dev "${DEVICE}" --argjson exp "${EXPIRE_AFTER}" \
        '{name: $name, unique_id: $uid, state_topic: ($base + "/state"),
          json_attributes_topic: ($base + "/attributes"),
          device_class: "connectivity", expire_after: $exp, device: $dev}')" -r
    publish "${HA_DISCOVERY_PREFIX}/sensor/${uid}_handshake/config" "$(jq -nc \
        --arg name "$2 last handshake" --arg uid "${uid}_handshake" --arg base "${base}" \
        --argjson dev "${DEVICE}" \
        '{name: $name, unique_id: $uid, state_topic: ($base + "/latest_handshake"),
          device_class: "timestamp", icon: "mdi:handshake", device: $dev}')" -r
}

##################################################################
# Un cycle de lecture et de publication
##################################################################
declare -A PREVIOUS=()

run_once() {
    local now out key value ips ip id name base handshake endpoint state latest attributes
    local connected=0 failed=0
    local -A HS=() EP=() RX=() TX=()
    now="$(date +%s)"

    # Lecture de l'état du tunnel (aucune clé secrète)
    if ! out="$(wg show "${WG_INTERFACE}" latest-handshakes 2>&1)"; then report_error "${out}"; return 1; fi
    while read -r key value; do [[ -n "${key}" ]] && HS["${key}"]="${value}"; done <<< "${out}"
    if ! out="$(wg show "${WG_INTERFACE}" endpoints 2>&1)"; then report_error "${out}"; return 1; fi
    while read -r key value; do [[ -n "${key}" ]] && EP["${key}"]="${value}"; done <<< "${out}"
    if ! out="$(wg show "${WG_INTERFACE}" transfer 2>&1)"; then report_error "${out}"; return 1; fi
    while read -r key rx tx; do [[ -n "${key}" ]] && RX["${key}"]="${rx}" && TX["${key}"]="${tx}"; done <<< "${out}"
    if ! out="$(wg show "${WG_INTERFACE}" allowed-ips 2>&1)"; then report_error "${out}"; return 1; fi

    # Republication périodique de la découverte
    if [[ "${HA_DISCOVERY}" == "true" ]] && (( now - LAST_DISCOVERY >= DISCOVERY_REFRESH )); then
        DISCOVERED=()
        publish_discovery_global || failed=1
        LAST_DISCOVERY="${now}"
    fi

    while read -r key ips; do
        [[ -z "${key}" ]] && continue
        # Première adresse autorisée du client, sans le masque
        ip="${ips%% *}"
        ip="${ip%%/*}"
        [[ -z "${ip}" || "${ip}" == "(none)" ]] && continue
        id="peer_${ip//[.:]/_}"
        name="${CLIENT_NAMES[${ip}]:-${ip}}"
        base="${MQTT_TOPIC}/${id}"

        handshake="${HS[${key}]:-0}"
        [[ "${handshake}" =~ ^[0-9]+$ ]] || handshake=0
        endpoint="${EP[${key}]:-}"
        [[ "${endpoint}" == "(none)" ]] && endpoint=""

        if (( handshake > 0 && now - handshake < OFFLINE_AFTER )); then
            state="ON"
            connected=$(( connected + 1 ))
        else
            state="OFF"
        fi
        latest=""
        (( handshake > 0 )) && latest="$(jq -nr --argjson t "${handshake}" '$t | todate')"

        if [[ "${HA_DISCOVERY}" == "true" && -z "${DISCOVERED[${id}]:-}" ]]; then
            publish_discovery_peer "${id}" "${name}" || failed=1
            DISCOVERED["${id}"]=1
        fi

        attributes="$(jq -nc --arg ip "${ip}" --arg endpoint "${endpoint}" --arg latest "${latest}" \
            --argjson rx "${RX[${key}]:-0}" --argjson tx "${TX[${key}]:-0}" \
            '{tunnel_ip: $ip, endpoint: $endpoint, latest_handshake: $latest,
              received_bytes: $rx, sent_bytes: $tx}')"
        publish "${base}/attributes" "${attributes}" || failed=1
        if [[ -n "${latest}" ]]; then
            publish "${base}/latest_handshake" "${latest}" || failed=1
        fi
        publish "${base}/state" "${state}" || failed=1

        # Journal uniquement lors d'un changement d'état
        if [[ "${PREVIOUS[${id}]:-}" != "${state}" ]]; then
            if [[ "${state}" == "ON" ]]; then
                log "${name} (${ip}) connected from ${endpoint:-unknown}"
            elif [[ -n "${PREVIOUS[${id}]:-}" ]]; then
                log "${name} (${ip}) disconnected"
            else
                log "${name} (${ip}) not connected"
            fi
            PREVIOUS["${id}"]="${state}"
        fi
    done <<< "${out}"

    publish "${MQTT_TOPIC}/connected" "${connected}" || failed=1
    publish "${MQTT_TOPIC}/status" "ok" || failed=1
    publish "${MQTT_TOPIC}/error" "" || failed=1
    publish "${MQTT_TOPIC}/last_run" "$(date -Iseconds)" || failed=1

    if (( failed == 0 )); then
        echo "${now}" > "${HEARTBEAT}"
    fi
    return "${failed}"
}

##################################################################
# Boucle principale (arrêt immédiat sur « docker stop »)
##################################################################
trap 'log "Stopping wireguard2mqtt"; exit 0' TERM INT

log "Starting wireguard2mqtt: interface ${WG_INTERFACE}, every ${INTERVAL} s, offline after ${OFFLINE_AFTER} s"
log "Sending to ${MQTT_HOST}:${MQTT_PORT} as clientID ${MQTT_ID}, topic ${MQTT_TOPIC}, options ${MQTT_OPTIONS}"
while true; do
    run_once
    sleep "${INTERVAL}" &
    wait $!
done
