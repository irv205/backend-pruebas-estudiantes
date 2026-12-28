#!/usr/bin/env bash
# Muestra la URL pública activa del Cloudflare Tunnel en el servidor remoto.
# Uso: ./scripts/tunnel-url.sh [host]
#   host: IP o hostname del servidor (default: 192.168.68.201)
#
# Ejemplos:
#   ./scripts/tunnel-url.sh
#   ./scripts/tunnel-url.sh 100.88.61.76   # via Tailscale
set -euo pipefail

HOST="${1:-192.168.68.201}"
SSH="ssh -i ~/.ssh/id_ed25519 -o ConnectTimeout=10 irv205@$HOST"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'

# Buscar el contenedor tunnel activo
TUNNEL_CONTAINER=$($SSH "docker ps --format '{{.Names}}' | grep tunnel | grep -v coolify | head -1" 2>/dev/null || true)

if [[ -z "$TUNNEL_CONTAINER" ]]; then
  printf "${RED}[error]${NC} No hay ningún contenedor tunnel corriendo en %s\n" "$HOST" >&2
  exit 1
fi

# Leer URL de los logs
URL=$($SSH "docker logs $TUNNEL_CONTAINER 2>&1 | grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' | head -1" 2>/dev/null || true)

if [[ -z "$URL" ]]; then
  printf "${YELLOW}[warn]${NC} El túnel está corriendo pero aún no tiene URL (arrancando...).\n" >&2
  printf "Contenedor: %s\n" "$TUNNEL_CONTAINER" >&2
  exit 1
fi

# Verificar que la URL responde
HTTP_CODE=$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 "$URL/health/ready" 2>/dev/null || echo "000")

printf "\n${GREEN}════════════════════════════════════════════════════${NC}\n"
printf "${GREEN}  URL pública activa — comparte con tus estudiantes${NC}\n"
printf "${GREEN}════════════════════════════════════════════════════${NC}\n"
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

# Imprimir solo la URL raíz a stdout para uso en scripts
printf "%s\n" "$URL"
