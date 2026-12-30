#!/usr/bin/env bash
# Importa los usuarios de PostgreSQL (athena_db) al realm de Keycloak.
# Idempotente: crea o actualiza usuarios y su password sin recrear el realm,
# los clientes ni los roles. Pensado para recuperar un H2 perdido sin tener
# que volver a dar de alta los usuarios a mano en el Admin Console.
#
# Uso en el servidor (con Keycloak y postgres_db arrancados):
#   cd /opt/edenahealth/signes-keycloak && git pull
#   sudo INITIAL_PASSWORD='Edena2026' ./scripts/import-users-from-db.sh
#
# Variables opcionales:
#   KEYCLOAK_ADMIN_PASSWORD (por defecto la de secrets.env o Asd.123+-)
#   INITIAL_PASSWORD        (por defecto Edena2026; debe cumplir
#                            ^(?=.*[a-zA-Z])(?=.*\d)[a-zA-Z\d]{8,}$ para
#                            /api/auth/signin de login-services)
#   PGDB_DATABASE, PGDB_USER, PG_CONTAINER, CONTAINER, REALM
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

CONTAINER="${CONTAINER:-keycloak}"
PG_CONTAINER="${PG_CONTAINER:-postgres_db}"
REALM="${REALM:-edenahealth-realm}"
DB_NAME="${PGDB_DATABASE:-athena_db}"
DB_USER="${PGDB_USER:-postgres}"
INITIAL_PASSWORD="${INITIAL_PASSWORD:-Edena2026}"
KC_URL="${KC_URL:-http://localhost:8080/auth}"

env_get() {
  local file="$1" key="$2"
  [[ -f "$file" ]] || return 0
  sed -n "s|^${key}=\(.*\)$|\1|p" "$file" | tr -d '\r' | head -n1
}

ADMIN_USER="${KEYCLOAK_ADMIN:-$(env_get "${REPO_DIR}/secrets.env" KEYCLOAK_ADMIN)}"
ADMIN_PASS="${KEYCLOAK_ADMIN_PASSWORD:-$(env_get "${REPO_DIR}/secrets.env" KEYCLOAK_ADMIN_PASSWORD)}"
ADMIN_USER="${ADMIN_USER:-admin}"
ADMIN_PASS="${ADMIN_PASS:-Asd.123+-}"

log() { echo -e "\033[0;36m[import-users]\033[0m $*"; }
ok()  { echo -e "\033[0;32m[ok]\033[0m $*"; }
die() { echo -e "\033[0;31m[error]\033[0m $*" >&2; exit 1; }

if [[ ! "$INITIAL_PASSWORD" =~ ^[a-zA-Z0-9]{8,}$ ]] \
    || [[ ! "$INITIAL_PASSWORD" =~ [a-zA-Z] ]] \
    || [[ ! "$INITIAL_PASSWORD" =~ [0-9] ]]; then
  die "INITIAL_PASSWORD debe tener >=8 caracteres, solo letras/numeros, y al menos una letra y un numero"
fi

KC=(docker exec "$CONTAINER" /opt/keycloak/bin/kcadm.sh)

log "Esperando a Keycloak y autenticando como '${ADMIN_USER}'..."
ready=0
for _ in $(seq 1 60); do
  if "${KC[@]}" config credentials --server "$KC_URL" --realm master \
      --user "$ADMIN_USER" --password "$ADMIN_PASS" >/dev/null 2>&1; then
    ready=1; break
  fi
  sleep 3
done
[[ "$ready" -eq 1 ]] || die "No se pudo autenticar contra Keycloak en ${KC_URL}"

"${KC[@]}" get "realms/${REALM}" >/dev/null 2>&1 \
  || die "No existe el realm '${REALM}'. Ejecuta antes: sudo ./deploy-all.sh --skip-build"

log "Leyendo usuarios de ${PG_CONTAINER}/${DB_NAME}..."
rows="$(docker exec "$PG_CONTAINER" psql -U "$DB_USER" -d "$DB_NAME" -t -A -F '|' \
  -c "SELECT u.usuario, COALESCE(u.email,''), COALESCE(p.nombre,''),
             COALESCE(p.segundo_nombre,''), COALESCE(p.apellido,''),
             COALESCE(p.segundo_apellido,''), COALESCE(u.estado,'A')
      FROM public.usuario u
      LEFT JOIN public.persona p ON p.id = u.persona_id
      WHERE u.usuario IS NOT NULL
      ORDER BY u.id;")" \
  || die "No se pudo consultar public.usuario en ${DB_NAME}"

created=0 updated=0
while IFS='|' read -r username email first second_first last second_last estado; do
  [[ -n "$username" ]] || continue
  first_name="$(echo "${first} ${second_first}" | xargs)"
  last_name="$(echo "${last} ${second_last}" | xargs)"
  enabled="true"
  [[ "$estado" == "I" || "$estado" == "D" ]] && enabled="false"

  uid="$("${KC[@]}" get users -r "$REALM" -q "username=${username}" \
      --fields id --format csv --noquotes 2>/dev/null | tr -d '\r' | head -n1 || true)"

  if [[ -z "$uid" ]]; then
    "${KC[@]}" create users -r "$REALM" \
      -s "username=${username}" \
      -s "enabled=${enabled}" \
      -s emailVerified=true \
      ${email:+-s "email=${email}"} \
      ${first_name:+-s "firstName=${first_name}"} \
      ${last_name:+-s "lastName=${last_name}"} >/dev/null
    created=$((created + 1))
    echo "  + creado:   ${username}"
  else
    "${KC[@]}" update "users/${uid}" -r "$REALM" \
      -s "enabled=${enabled}" \
      -s emailVerified=true \
      ${email:+-s "email=${email}"} \
      ${first_name:+-s "firstName=${first_name}"} \
      ${last_name:+-s "lastName=${last_name}"} >/dev/null
    updated=$((updated + 1))
    echo "  ~ actualizado: ${username}"
  fi

  "${KC[@]}" set-password -r "$REALM" --username "$username" \
    --new-password "$INITIAL_PASSWORD" >/dev/null
done <<<"$rows"

ok "Usuarios importados en ${REALM}: ${created} creados, ${updated} actualizados"
echo ""
log "Password asignado a TODOS los usuarios: ${INITIAL_PASSWORD}"
log "Cambiala en Keycloak Admin -> Users -> Credentials (o con INITIAL_PASSWORD=... ./scripts/import-users-from-db.sh)"
echo ""
log "Verificacion (usuarios en ${REALM}):"
"${KC[@]}" get users -r "$REALM" --fields username,email,enabled --format csv
