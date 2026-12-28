#!/usr/bin/env bash
# Muestra la URL pública activa del Cloudflare Tunnel.
# Uso: ./scripts/tunnel-url.sh [--env local|server] [--host <ip>]
#
# Ejemplos:
#   ./scripts/tunnel-url.sh --env local               # Docker local
#   ./scripts/tunnel-url.sh --env server              # servidor remoto (default)
#   ./scripts/tunnel-url.sh --env server --host 100.88.61.76  # via Tailscale
set -euo pipefail

ENV="server"
HOST="192.168.68.201"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --env)  ENV="$2";  shift 2 ;;
    --host) HOST="$2"; shift 2 ;;
    *) printf "Argumento desconocido: %s\n" "$1" >&2; exit 1 ;;
  esac
done

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'

get_tunnel_container() {
  local cmd="docker ps --format '{{.Names}}' | grep tunnel | grep -v coolify | head -1"
  if [[ "$ENV" == "server" ]]; then
    ssh -i ~/.ssh/id_ed25519 -o ConnectTimeout=10 "irv205@$HOST" "$cmd" 2>/dev/null || true
  else
    eval "$cmd" 2>/dev/null || true
  fi
}

get_tunnel_logs() {
  local container="$1"
  local cmd="docker logs $container 2>&1 | grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' | head -1"
  if [[ "$ENV" == "server" ]]; then
    ssh -i ~/.ssh/id_ed25519 "irv205@$HOST" "$cmd" 2>/dev/null || true
  else
    eval "$cmd" 2>/dev/null || true
  fi
}

TUNNEL_CONTAINER=$(get_tunnel_container)

if [[ -z "$TUNNEL_CONTAINER" ]]; then
  printf "${RED}[error]${NC} No hay ningún contenedor tunnel corriendo"
  [[ "$ENV" == "server" ]] && printf " en %s" "$HOST"
  printf "\n" >&2
  exit 1
fi

URL=$(get_tunnel_logs "$TUNNEL_CONTAINER")

if [[ -z "$URL" ]]; then
  printf "${YELLOW}[warn]${NC} El túnel está corriendo pero aún no tiene URL (arrancando...).\n" >&2
  printf "Contenedor: %s\n" "$TUNNEL_CONTAINER" >&2
  exit 1
fi

HTTP_CODE=$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 "$URL/health/ready" 2>/dev/null || echo "000")

printf "\n${GREEN}════════════════════════════════════════════════════${NC}\n"
printf "${GREEN}  URL pública activa — comparte con tus estudiantes${NC}\n"
printf "${GREEN}════════════════════════════════════════════════════${NC}\n"
printf "  Ambiente: %s" "$ENV"
[[ "$ENV" == "server" ]] && printf " (%s)" "$HOST"
printf "\n"
printf "  Portal:  %s/portal\n" "$URL"
printf "  Swagger: %s/docs\n" "$URL"
printf "  API:     %s/api/v1\n" "$URL"
printf "\n"
if [[ "$HTTP_CODE" == "200" ]]; then
  printf "  Estado:  ${GREEN}OK${NC} (/health/ready respondió 200)\n"
else
  printf "  Estado:  ${YELLOW}ADVERTENCIA${NC} — /health/ready devolvió %s\n" "$HTTP_CODE"
  printf "           El túnel puede estar propagándose, espera unos segundos.\n"
fi
printf "  Contenedor: %s\n" "$TUNNEL_CONTAINER"
printf "${GREEN}════════════════════════════════════════════════════${NC}\n\n"

printf "%s\n" "$URL"
