# syntax=docker/dockerfile:1
FROM alpine:3.24.4

ENV TZ=Europe/Paris

# Les labels de version et de date sont ajoutés par docker/metadata-action
LABEL org.opencontainers.image.authors="Pierre Ganansia" \
      org.opencontainers.image.title="wireguard2mqtt" \
      org.opencontainers.image.description="WireGuard peers status through MQTT for Home Assistant" \
      org.opencontainers.image.url="https://github.com/pganansia/wireguard2mqtt" \
      org.opencontainers.image.source="https://github.com/pganansia/wireguard2mqtt" \
      org.opencontainers.image.licenses="Apache-2.0"

# Mise à jour des paquets de l'image de base : intègre les correctifs de
# sécurité publiés par Alpine depuis la création de l'étiquette alpine:3.24.x.
# wireguard-tools-wg fournit uniquement la commande « wg ».
# hadolint ignore=DL3017,DL3018
RUN apk upgrade --no-cache \
    && apk add --no-cache bash jq mosquitto-clients tzdata wireguard-tools-wg

COPY --chmod=755 wireguard2mqtt.sh /app/wireguard2mqtt.sh
COPY --chmod=755 entrypoint.sh /entrypoint.sh

# Le conteneur est sain tant que les cycles de publication réussissent
HEALTHCHECK --interval=2m --timeout=10s CMD ["/app/wireguard2mqtt.sh", "--healthcheck"]

ENTRYPOINT ["/entrypoint.sh"]
