#!/usr/bin/env bash
# Deploy backend-pruebas: local (docker compose) o servidor (Coolify API).
# Uso: ./scripts/coolify-deploy.sh --env <local|server> [opciones]
#
# Opciones comunes:
#   --env     local | server (default: server)
#   --force   local: borra volúmenes y recrea. server: elimina y recrea la app.
# Solo para --env server:
#   --token   API token de Coolify (o env COOLIFY_TOKEN)
#   --host    URL base de Coolify (default: http://192.168.68.201:8000)
#
# Ejemplos:
#   ./scripts/coolify-deploy.sh --env local
#   ./scripts/coolify-deploy.sh --env server --token <token>
#   COOLIFY_TOKEN=<token> ./scripts/coolify-deploy.sh --env server --force
set -euo pipefail

# ── Colores ────────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'
log()  { printf "${GREEN}[deploy]${NC} %s\n" "$*"; }
warn() { printf "${YELLOW}[warn]${NC}  %s\n" "$*"; }
err()  { printf "${RED}[error]${NC} %s\n" "$*" >&2; exit 1; }
step() { printf "\n${CYAN}▶ %s${NC}\n" "$*"; }

# ── Argumentos ────────────────────────────────────────────────────────────
ENV="server"
TOKEN="${COOLIFY_TOKEN:-}"
HOST="http://192.168.68.201:8000"
FORCE=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --env)   ENV="$2";   shift 2 ;;
    --token) TOKEN="$2"; shift 2 ;;
    --host)  HOST="$2";  shift 2 ;;
    --force) FORCE=true; shift ;;
    *) err "Argumento desconocido: $1" ;;
  esac
done

[[ "$ENV" == "local" || "$ENV" == "server" ]] || err "--env debe ser 'local' o 'server'"

# ── Modo local ────────────────────────────────────────────────────────────
if [[ "$ENV" == "local" ]]; then
  step "Deploy local (docker compose)"

  if [[ "$FORCE" == true ]]; then
    warn "--force: deteniendo y eliminando volúmenes existentes..."
    docker compose -f docker-compose.yml down -v 2>/dev/null || true
    log "Contenedores y volúmenes eliminados"
  fi

  docker compose -f docker-compose.yml up --build -d
  log "Servicios levantados. Esperando healthcheck de la app..."
  until docker compose -f docker-compose.yml ps app | grep -q "healthy"; do sleep 5; done

  printf "\n${GREEN}════════════════════════════════════════════════════${NC}\n"
  printf "${GREEN}  Deploy local listo${NC}\n"
  printf "${GREEN}════════════════════════════════════════════════════${NC}\n"
  printf "  API:     http://localhost:${APP_HOST_PORT:-3000}/api/v1\n"
  printf "  Swagger: http://localhost:${APP_HOST_PORT:-3000}/docs\n"
  printf "  Health:  http://localhost:${APP_HOST_PORT:-3000}/health/ready\n"
  printf "${GREEN}════════════════════════════════════════════════════${NC}\n\n"
  exit 0
fi

# ── Modo server (Coolify) ─────────────────────────────────────────────────
[[ -n "$TOKEN" ]] || err "Se requiere --token o COOLIFY_TOKEN para --env server"
BASE="$HOST/api/v1"

# ── IDs fijos (servidor localhost y proyecto backend-pruebas) ─────────────
SERVER_UUID="eujjjlslpyos1ng6c7fgvswh"
PROJECT_UUID="l3exuiormqbwa4qngcxuf2m4"
ENVIRONMENT="production"
GIT_REPO="irv205/backend-pruebas-estudiantes"
GIT_BRANCH="main"
APP_NAME="backend-pruebas"

# ── Helpers HTTP ──────────────────────────────────────────────────────────
api_get()    { curl -sf "$BASE$1" -H "Authorization: Bearer $TOKEN"; }
api_post()   { curl -sf -X POST   "$BASE$1" -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" -d "$2"; }
api_patch()  { curl -sf -X PATCH  "$BASE$1" -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" -d "$2"; }
api_delete() { curl -sf -X DELETE "$BASE$1" -H "Authorization: Bearer $TOKEN"; }

# ── 1. Verificar conectividad ─────────────────────────────────────────────
step "Verificando conexión con Coolify"
VERSION=$(api_get "/version" || err "No se pudo conectar a Coolify en $HOST")
log "Coolify $VERSION — OK"

# ── 2. Buscar o crear la aplicación ──────────────────────────────────────
step "Buscando aplicación existente"
APPS=$(api_get "/applications")
APP_UUID=$(echo "$APPS" | python3 -c "
import json,sys
apps=json.load(sys.stdin)
for a in apps:
    if a.get('git_repository','') == '$GIT_REPO' and a.get('git_branch','') == '$GIT_BRANCH':
        print(a['uuid'])
        break
" 2>/dev/null || true)

IS_NEW_APP=false

if [[ -n "$APP_UUID" ]]; then
  if [[ "$FORCE" == true ]]; then
    warn "Aplicación existente encontrada ($APP_UUID). --force: eliminando..."
    api_delete "/applications/$APP_UUID?delete_configurations=true&delete_volumes=false" \
      || err "No se pudo eliminar. ¿El token tiene permiso 'delete'?"
    APP_UUID=""
    log "Aplicación eliminada"
  else
    warn "Aplicación ya existe (uuid: $APP_UUID). Usando la existente."
    warn "Usa --force para recrearla desde cero."
  fi
fi

if [[ -z "$APP_UUID" ]]; then
  step "Creando aplicación en Coolify"
  RESULT=$(api_post "/applications/public" "{
    \"project_uuid\": \"$PROJECT_UUID\",
    \"server_uuid\": \"$SERVER_UUID\",
    \"environment_name\": \"$ENVIRONMENT\",
    \"build_pack\": \"dockercompose\",
    \"git_repository\": \"https://github.com/$GIT_REPO\",
    \"git_branch\": \"$GIT_BRANCH\",
    \"name\": \"$APP_NAME\",
    \"instant_deploy\": false
  }")
  APP_UUID=$(echo "$RESULT" | python3 -c "import json,sys; print(json.load(sys.stdin)['uuid'])")
  IS_NEW_APP=true
  log "Aplicación creada: $APP_UUID"
fi

# ── 3. Generar o reutilizar secretos ─────────────────────────────────────
# En apps existentes se leen los secretos actuales para no romper el volumen
# de postgres (que fue inicializado con la contraseña original).
step "Configurando secretos"
if [[ "$IS_NEW_APP" == true ]]; then
  JWT_ACCESS_SECRET=$(openssl rand -hex 32)
  JWT_REFRESH_SECRET=$(openssl rand -hex 32)
  POSTGRES_PASSWORD=$(openssl rand -hex 16)
  log "Secretos nuevos generados"
else
  EXISTING_ENVS=$(api_get "/applications/$APP_UUID/envs")
  JWT_ACCESS_SECRET=$(echo "$EXISTING_ENVS" | python3 -c "
import json,sys
envs=json.load(sys.stdin)
for e in envs:
    if e.get('key') == 'JWT_ACCESS_SECRET': print(e.get('value','')); break
" 2>/dev/null || true)
  JWT_REFRESH_SECRET=$(echo "$EXISTING_ENVS" | python3 -c "
import json,sys
envs=json.load(sys.stdin)
for e in envs:
    if e.get('key') == 'JWT_REFRESH_SECRET': print(e.get('value','')); break
" 2>/dev/null || true)
  POSTGRES_PASSWORD=$(echo "$EXISTING_ENVS" | python3 -c "
import json,sys
envs=json.load(sys.stdin)
for e in envs:
    if e.get('key') == 'POSTGRES_PASSWORD': print(e.get('value','')); break
" 2>/dev/null || true)

  # Fallback: generar si no existen (app recién creada sin envs)
  [[ -n "$JWT_ACCESS_SECRET" ]]  || JWT_ACCESS_SECRET=$(openssl rand -hex 32)
  [[ -n "$JWT_REFRESH_SECRET" ]] || JWT_REFRESH_SECRET=$(openssl rand -hex 32)
  [[ -n "$POSTGRES_PASSWORD" ]]  || POSTGRES_PASSWORD=$(openssl rand -hex 16)
  log "Secretos existentes reutilizados"
fi

# ── 4. Actualizar configuración de la app ────────────────────────────────
step "Configurando docker-compose location y healthcheck"
api_patch "/applications/$APP_UUID" '{
  "docker_compose_location": "/docker-compose.coolify.yml",
  "health_check_path": "/health/ready",
  "health_check_port": "3000",
  "health_check_interval": 10,
  "health_check_timeout": 5,
  "health_check_retries": 12,
  "health_check_start_period": 30,
  "health_check_enabled": true,
  "is_auto_deploy_enabled": true
}' > /dev/null
log "Configuración actualizada"

# ── 5. Variables de entorno ───────────────────────────────────────────────
step "Configurando variables de entorno"

DATABASE_URL="postgresql://practicas:${POSTGRES_PASSWORD}@postgres:5432/practicas?schema=public"

ENV_VARS=$(python3 -c "
import json
vars = [
  ('NODE_ENV',                    'development'),
  ('PORT',                        '3000'),
  ('APP_HOST_PORT',               '3000'),
  ('POSTGRES_USER',               'practicas'),
  ('POSTGRES_PASSWORD',           '$POSTGRES_PASSWORD'),
  ('POSTGRES_DB',                 'practicas'),
  ('DATABASE_URL',                '$DATABASE_URL'),
  ('JWT_ACCESS_SECRET',           '$JWT_ACCESS_SECRET'),
  ('JWT_REFRESH_SECRET',          '$JWT_REFRESH_SECRET'),
  ('JWT_ACCESS_TTL',              '15m'),
  ('JWT_REFRESH_TTL_DAYS',        '30'),
  ('CORS_ORIGIN',                 '*'),
  ('SMTP_HOST',                   'mailpit'),
  ('SMTP_PORT',                   '1025'),
  ('SMTP_FROM',                   'Backend Practicas <no-reply@practicas.local>'),
  ('PUBLIC_BASE_URL',             'http://localhost:3000'),
  ('DEMO_SPACE_SLUG',             'demo-publico'),
  ('SANDBOX_TTL_HOURS',           '72'),
  ('SANDBOX_PRODUCT_QUOTA',       '100'),
  ('FILES_STORAGE',               'local'),
  ('FILES_LOCAL_DIR',             './storage/uploads'),
  ('FILE_MAX_SIZE_BYTES',         '5242880'),
  ('FILE_ALLOWED_MIME_TYPES',     'image/png,image/jpeg,image/gif,image/webp,application/pdf,text/plain'),
  ('SPACE_FILE_QUOTA_BYTES',      '104857600'),
  ('SPACE_FILE_QUOTA_COUNT',      '50'),
  ('SCENARIO_MAX_DELAY_MS',       '3000'),
  ('SCENARIO_MAX_CONCURRENCY',    '5'),
  ('SCENARIO_LARGE_VOLUME_COUNT', '500'),
  ('REDIS_URL',                   'redis://redis:6379'),
  ('JOBS_QUEUE_MODE',             'redis'),
  ('JOBS_RETENTION_HOURS',        '24'),
]
print(json.dumps({'data': [{'key': k, 'value': v} for k, v in vars]}))
")

api_patch "/applications/$APP_UUID/envs/bulk" "$ENV_VARS" > /dev/null
log "$(echo "$ENV_VARS" | python3 -c "import json,sys; d=json.load(sys.stdin); print(len(d['data']),'variables configuradas')")"

# ── 6. Disparar deploy ────────────────────────────────────────────────────
step "Iniciando deploy"
DEPLOY=$(api_post "/deploy" "{\"uuid\":\"$APP_UUID\",\"force\":false}")
DEPLOY_UUID=$(echo "$DEPLOY" | python3 -c "import json,sys; print(json.load(sys.stdin)['deployments'][0]['deployment_uuid'])")
log "Deploy en cola: $DEPLOY_UUID"

# ── 7. Configurar webhook en GitHub ──────────────────────────────────────
WEBHOOK_URL="$HOST/api/v1/deploy?uuid=$APP_UUID&force=false"
WEBHOOK_ID=""

step "Configurando webhook en GitHub"
if ! command -v gh &>/dev/null; then
  warn "gh CLI no encontrado. Instálalo desde https://cli.github.com para configurar el webhook automáticamente."
elif ! gh auth status &>/dev/null; then
  warn "gh CLI no está autenticado. Ejecuta 'gh auth login' y vuelve a correr el script."
else
  # Buscar si ya existe un webhook apuntando a esta app
  EXISTING_HOOK=$(gh api "repos/$GIT_REPO/hooks" 2>/dev/null | python3 -c "
import json,sys
hooks=json.load(sys.stdin)
for h in hooks:
    if '$APP_UUID' in h.get('config',{}).get('url',''):
        print(h['id'])
        break
" 2>/dev/null || true)

  if [[ -n "$EXISTING_HOOK" ]]; then
    warn "Webhook ya existe (id: $EXISTING_HOOK). Actualizando URL..."
    gh api "repos/$GIT_REPO/hooks/$EXISTING_HOOK" --method PATCH \
      -f "config[url]=$WEBHOOK_URL" \
      -f "config[content_type]=json" \
      -f "config[insecure_ssl]=0" \
      -F "active=true" > /dev/null
    WEBHOOK_ID="$EXISTING_HOOK"
    log "Webhook actualizado (id: $WEBHOOK_ID)"
  else
    RESULT=$(gh api "repos/$GIT_REPO/hooks" --method POST \
      -f "config[url]=$WEBHOOK_URL" \
      -f "config[content_type]=json" \
      -f "config[insecure_ssl]=0" \
      -f "events[]=push" \
      -F "active=true" 2>&1)
    WEBHOOK_ID=$(echo "$RESULT" | python3 -c "import json,sys; print(json.load(sys.stdin)['id'])" 2>/dev/null || true)
    if [[ -n "$WEBHOOK_ID" ]]; then
      log "Webhook creado en GitHub (id: $WEBHOOK_ID)"
    else
      warn "No se pudo crear el webhook: $RESULT"
    fi
  fi
fi

# ── 8. Resumen ────────────────────────────────────────────────────────────
printf "\n${GREEN}════════════════════════════════════════════════════${NC}\n"
printf "${GREEN}  Deploy iniciado exitosamente${NC}\n"
printf "${GREEN}════════════════════════════════════════════════════${NC}\n"
printf "  App UUID:    %s\n" "$APP_UUID"
printf "  Deploy UUID: %s\n" "$DEPLOY_UUID"
printf "  Coolify UI:  %s\n" "$HOST"
printf "  Logs:        %s/project/%s/environment/%s/application/%s/logs\n" "$HOST" "$PROJECT_UUID" "$ENVIRONMENT" "$APP_UUID"
printf "\n"
printf "  Webhook GitHub → Coolify:\n"
printf "  URL:        %s\n" "$WEBHOOK_URL"
if [[ -n "$WEBHOOK_ID" ]]; then
  printf "  Hook ID:    %s\n" "$WEBHOOK_ID"
  printf "  Estado:     activo — cada push a '%s' dispara un redeploy\n" "$GIT_BRANCH"
fi
printf "${GREEN}════════════════════════════════════════════════════${NC}\n\n"
