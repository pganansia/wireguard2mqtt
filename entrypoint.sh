#!/bin/bash
##################################################################
# Point d'entrée du conteneur : prépare le fichier d'options de
# mosquitto_pub, vérifie l'accès au tunnel WireGuard, puis lance
# la boucle de publication.
##################################################################
set -e

WG_INTERFACE="${WG_INTERFACE:-wg0}"
RUN_DIR=/run/wireguard2mqtt
mkdir -p "${RUN_DIR}"

##################################################################
# Identifiants MQTT : écrits dans le fichier d'options lu
# automatiquement par mosquitto_pub ($XDG_CONFIG_HOME/mosquitto_pub),
# lisible par root seulement, pour qu'ils n'apparaissent pas dans
# la liste des processus.
##################################################################
umask 077
export XDG_CONFIG_HOME="${RUN_DIR}"
{
    echo "-h ${MQTT_HOST:-localhost}"
    echo "-p ${MQTT_PORT:-1883}"
    if [[ -n "${MQTT_USER:-}" ]]; then
        echo "-u ${MQTT_USER}"
    fi
    if [[ -n "${MQTT_PASS:-}" ]]; then
        echo "-P ${MQTT_PASS}"
    fi
} > "${RUN_DIR}/mosquitto_pub"
unset MQTT_PASS

##################################################################
# Accès au tunnel : nécessite network_mode: host et NET_ADMIN
##################################################################
if ! wg show "${WG_INTERFACE}" public-key > /dev/null 2>&1; then
    echo "Cannot read WireGuard interface ${WG_INTERFACE}."
    echo "Check that it exists on the host and that the container runs with"
    echo "'network_mode: host' and 'cap_add: [NET_ADMIN]'. Retrying every cycle."
fi

exec /app/wireguard2mqtt.sh
