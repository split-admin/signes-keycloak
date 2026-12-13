#!/usr/bin/env bash
# Corrige las URLs del cliente publico de Keycloak para el dominio actual.
# No recrea el contenedor: actualiza el realm que YA esta corriendo (Admin API).
#
# Uso (en el servidor, con Keycloak arriba):
#   KEYCLOAK_ADMIN_PASSWORD='TU_PASSWORD' ./scripts/fix-realm-client.sh
#
# Dev / otro dominio:
#   BASE_URL=https://dev-edenahealth.ink KEYCLOAK_ADMIN_PASSWORD='...' ./scripts/fix-realm-client.sh
#
# Opcional: sincronizar CLIENT_SECRET del cliente privado en los .env de los backends
#   ENV_ROOT=/opt/edenahealth KEYCLOAK_ADMIN_PASSWORD='...' ./scripts/fix-realm-client.sh
#   (para regenerarlo: REGENERATE_SECRET=true ... ; luego reinicia los backends)
set -euo pipefail

CONTAINER="${CONTAINER:-keycloak}"
KEYCLOAK_URL="${KEYCLOAK_URL:-http://localhost:8080/auth}"   # URL interna del contenedor
REALM="${REALM:-edenahealth-realm}"
CLIENT_ID="${CLIENT_ID:-edenahealth-client-public}"
API_CLIENT_ID="${API_CLIENT_ID:-edenahealth-client-api}"
BASE_URL="${BASE_URL:-https://edenahealth.ink}"
ADMIN_USER="${KEYCLOAK_ADMIN:-admin}"
ADMIN_PASS="${KEYCLOAK_ADMIN_PASSWORD:?Define KEYCLOAK_ADMIN_PASSWORD}"
ENV_ROOT="${ENV_ROOT:-}"
REGENERATE_SECRET="${REGENERATE_SECRET:-false}"

KC=(docker exec "$CONTAINER" /opt/keycloak/bin/kcadm.sh)

log() { echo -e "\033[0;36m[realm-fix]\033[0m $*"; }
ok()  { echo -e "\033[0;32m[ok]\033[0m $*"; }
die() { echo -e "\033[0;31m[error]\033[0m $*" >&2; exit 1; }

command -v docker >/dev/null 2>&1 || die "Docker no esta disponible"
docker inspect "$CONTAINER" >/dev/null 2>&1 || die "No existe el contenedor '$CONTAINER'"

log "Esperando Keycloak en $KEYCLOAK_URL ..."
for _ in $(seq 1 60); do
  if curl -sf "$KEYCLOAK_URL/realms/master/.well-known/openid-configuration" >/dev/null; then
    break
  fi
  sleep 3
done
curl -sf "$KEYCLOAK_URL/realms/master/.well-known/openid-configuration" >/dev/null \
  || die "Keycloak no respondio en $KEYCLOAK_URL"

log "Autenticando como '$ADMIN_USER' ..."
"${KC[@]}" config credentials --server "$KEYCLOAK_URL" --realm master \
  --user "$ADMIN_USER" --password "$ADMIN_PASS" >/dev/null

log "Buscando client '$CLIENT_ID' en realm '$REALM' ..."
CID=$("${KC[@]}" get clients -r "$REALM" -q clientId="$CLIENT_ID" \
  --fields id --format csv --noquotes | tr -d '\r' | head -n1)
[[ -n "$CID" ]] || die "No existe el client '$CLIENT_ID' en el realm '$REALM'"

log "Actualizando URLs a $BASE_URL ..."
"${KC[@]}" update "clients/$CID" -r "$REALM" \
  -s "rootUrl=$BASE_URL" \
  -s "baseUrl=$BASE_URL" \
  -s "adminUrl=$BASE_URL" \
  -s "redirectUris=[\"$BASE_URL/*\",\"http://localhost:8080\"]" \
  -s 'webOrigins=["+"]' \
  -s "attributes.\"post.logout.redirect.uris\"=$BASE_URL/*"
ok "Cliente publico actualizado."

# El frontend pide tokens con el cliente publico, pero los backends validan la
# audiencia del cliente privado. Aseguramos el mapper de audiencia.
log "Verificando mapper de audiencia '$API_CLIENT_ID' ..."
MAPPERS=$("${KC[@]}" get "clients/$CID/protocol-mappers/models" -r "$REALM" || true)
if grep -q "$API_CLIENT_ID" <<<"$MAPPERS"; then
  ok "Mapper de audiencia ya existe."
else
  "${KC[@]}" create "clients/$CID/protocol-mappers/models" -r "$REALM" \
    -s "name=audience-$API_CLIENT_ID" \
    -s protocol=openid-connect \
    -s protocolMapper=oidc-audience-mapper \
    -s "config.\"included.client.audience\"=$API_CLIENT_ID" \
    -s 'config."access.token.claim"=true' \
    -s 'config."id.token.claim"=false' >/dev/null
  ok "Mapper de audiencia creado."
fi

# Opcional: sincronizar CLIENT_SECRET del cliente privado en los .env del servidor.
if [[ -n "$ENV_ROOT" ]]; then
  APICID=$("${KC[@]}" get clients -r "$REALM" -q clientId="$API_CLIENT_ID" \
    --fields id --format csv --noquotes | tr -d '\r' | head -n1)
  [[ -n "$APICID" ]] || die "No existe el client '$API_CLIENT_ID'"

  if [[ "$REGENERATE_SECRET" == "true" ]]; then
    log "Regenerando CLIENT_SECRET de '$API_CLIENT_ID' ..."
    "${KC[@]}" create "clients/$APICID/client-secret" -r "$REALM" >/dev/null
  fi

  SECRET=$("${KC[@]}" get "clients/$APICID/client-secret" -r "$REALM" \
    | sed -n 's/.*"value"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1)
  [[ -n "$SECRET" ]] || die "No se pudo leer el client-secret"

  log "Actualizando CLIENT_SECRET en $ENV_ROOT/*/.env ..."
  updated=0
  for f in "$ENV_ROOT"/*/.env "$ENV_ROOT"/*/.env-prod; do
    [[ -f "$f" ]] || continue
    if grep -q '^CLIENT_SECRET=' "$f"; then
      sed -i "s|^CLIENT_SECRET=.*|CLIENT_SECRET=$SECRET|" "$f"
      echo "  actualizado: $f"
      updated=$((updated + 1))
    fi
  done
  ok "Archivos actualizados: $updated. Reinicia los backends para que tomen el nuevo secret."
fi

echo ""
log "Verificacion:"
"${KC[@]}" get "clients/$CID" -r "$REALM" | grep -E '"(rootUrl|baseUrl|redirectUris|webOrigins|post.logout.redirect.uris)"' || true
echo ""
ok "Listo. Prueba el login en $BASE_URL"
