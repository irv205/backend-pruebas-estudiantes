#!/usr/bin/env bash
# Gestiona cloudflared como proceso en segundo plano para este proyecto.
# Almacena PID, logs y URL en run/ (local, ignorado por Git).
# Uso: ./tunnel.sh {start|stop|status|restart|logs}
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"
cd "$PROJECT_ROOT"

RUN_DIR="$PROJECT_ROOT/run"
PID_FILE="$RUN_DIR/cloudflared.pid"
LOG_FILE="$RUN_DIR/cloudflared.log"
URL_FILE="$RUN_DIR/tunnel-url.txt"
ENV_FILE="$PROJECT_ROOT/.env"

log()  { printf '[tunnel] %s\n' "$*"; }
warn() { printf '[tunnel] AVISO: %s\n' "$*" >&2; }
err()  { printf '[tunnel] ERROR: %s\n' "$*" >&2; exit 1; }

read_port() {
  local port=""
  if [[ -f "$ENV_FILE" ]]; then
    port="$(sed -n 's/^[[:space:]]*APP_HOST_PORT[[:space:]]*=[[:space:]]*\([^[:space:]#]*\).*/\1/p' \
      "$ENV_FILE" | tail -n1 | tr -d '\r')"
  fi
  printf '%s' "${port:-3000}"
}

is_running() {
  local pid
  [[ -f "$PID_FILE" ]] || return 1
  pid="$(cat "$PID_FILE" 2>/dev/null)" || return 1
  [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null
}

cmd_start() {
  if is_running; then
    log "El túnel ya está activo (PID $(cat "$PID_FILE"))."
    [[ -f "$URL_FILE" ]] && log "URL: $(cat "$URL_FILE")" || log "URL: (inicializando aún)"
    return 0
  fi

  command -v cloudflared >/dev/null 2>&1 || \
    err "cloudflared no está en el PATH. Instálalo desde: https://developers.cloudflare.com/cloudflare-one/connections/connect-networks/downloads/"

  local PORT pid url="" deadline
  PORT="$(read_port)"
  mkdir -p "$RUN_DIR"
  : > "$LOG_FILE"

  log "Iniciando cloudflared → http://127.0.0.1:${PORT}..."
  cloudflared tunnel --url "http://127.0.0.1:${PORT}" >> "$LOG_FILE" 2>&1 &
  pid=$!
  echo "$pid" > "$PID_FILE"
  log "cloudflared en segundo plano (PID $pid). Logs: run/cloudflared.log"

  log "Esperando URL pública (hasta 30 s)..."
  deadline=$((SECONDS + 30))
  while (( SECONDS < deadline )); do
    if ! kill -0 "$pid" 2>/dev/null; then
      rm -f "$PID_FILE"
      err "cloudflared terminó inesperadamente. Revisa: run/cloudflared.log"
    fi
    url="$(grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' "$LOG_FILE" 2>/dev/null | head -1 || true)"
    if [[ -n "$url" ]]; then
      printf '%s\n' "$url" > "$URL_FILE"
      printf '\n'
      printf '[tunnel] ============================================================\n'
      printf '[tunnel]   URL PÚBLICA — comparte esta con tus estudiantes:\n'
      printf '[tunnel]   %s\n' "$url"
      printf '[tunnel] ============================================================\n'
      printf '[tunnel]   Portal:  %s/portal\n' "$url"
      printf '[tunnel]   Swagger: %s/docs\n' "$url"
      printf '[tunnel]   API:     %s/api/v1\n' "$url"
      printf '[tunnel]\n'
      printf '[tunnel]   Postman: pega esta URL en tunnelUrl y ejecuta Portal › Manifiesto\n'
      printf '[tunnel]   Detener: ./tunnel.sh stop\n'
      printf '\n'
      return 0
    fi
    sleep 1
  done
  warn "No se obtuvo URL en 30 s. El proceso sigue corriendo; revisa: run/cloudflared.log"
}

cmd_stop() {
  if ! is_running; then
    log "El túnel no está activo."
    rm -f "$PID_FILE" "$URL_FILE"
    return 0
  fi
  local pid deadline
  pid="$(cat "$PID_FILE")"
  log "Deteniendo cloudflared (PID $pid)..."
  kill "$pid" 2>/dev/null || true
  deadline=$((SECONDS + 5))
  while (( SECONDS < deadline )) && kill -0 "$pid" 2>/dev/null; do
    sleep 1
  done
  kill -0 "$pid" 2>/dev/null && { kill -9 "$pid" 2>/dev/null || true; }
  rm -f "$PID_FILE" "$URL_FILE"
  log "Túnel detenido y URL eliminada."
}

cmd_status() {
  if is_running; then
    local pid
    pid="$(cat "$PID_FILE")"
    log "Estado: ACTIVO (PID $pid)"
    if [[ -f "$URL_FILE" ]]; then
      log "URL:    $(cat "$URL_FILE")"
    else
      warn "El proceso corre pero aún no hay URL disponible."
    fi
  else
    log "Estado: INACTIVO"
    if [[ -f "$URL_FILE" ]]; then
      warn "Existe run/tunnel-url.txt pero el proceso no corre (URL muerta). Eliminando."
      rm -f "$URL_FILE"
    fi
  fi
}

cmd_logs() {
  [[ -f "$LOG_FILE" ]] || err "No hay archivo de logs en run/cloudflared.log"
  tail -f "$LOG_FILE"
}

case "${1:-status}" in
  start)   cmd_start ;;
  stop)    cmd_stop ;;
  status)  cmd_status ;;
  restart) cmd_stop; cmd_start ;;
  logs)    cmd_logs ;;
  *)
    printf 'Uso: %s {start|stop|status|restart|logs}\n' "$0" >&2
    exit 2
    ;;
esac
