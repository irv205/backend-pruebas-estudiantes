#!/usr/bin/env bash
# Gestiona cloudflared como proceso en segundo plano para este proyecto.
# Almacena PID, logs y URL en run/ (local, ignorado por Git).
# Uso: ./tunnel.sh {start|stop|status|restart|logs|url}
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

read_url() {
  [[ -f "$URL_FILE" ]] || return 1
  local url
  url="$(tr -d '\r\n' < "$URL_FILE" 2>/dev/null || true)"
  [[ -n "$url" ]] || return 1
  printf '%s' "$url"
}

is_running() {
  local pid
  [[ -f "$PID_FILE" ]] || return 1
  pid="$(cat "$PID_FILE" 2>/dev/null || true)"
  [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null
}

local_health_ok() {
  local port code
  port="$(read_port)"
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "http://127.0.0.1:${port}/health/ready" 2>/dev/null || true)"
  [[ "$code" == "200" ]]
}

public_health_ok() {
  local url="${1%/}" code
  [[ -n "$url" ]] || return 1
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "${url}/health/ready" 2>/dev/null || true)"
  [[ "$code" == "200" ]]
}

public_http_code() {
  local url="${1%/}" path="${2:-/health/ready}" code
  [[ -n "$url" ]] || { printf '000'; return 0; }
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "${url}${path}" 2>/dev/null || true)"
  printf '%s' "${code:-000}"
}

url_looks_reachable() {
  # Cualquier respuesta HTTP (excepto 000/530) significa que el nombre resolvió y
  # el edge respondió. 530 = Cloudflare no encontró el túnel (quick tunnel muerto).
  local url="${1%/}" code
  [[ -n "$url" ]] || return 1
  code="$(public_http_code "$url" "/")"
  [[ -n "$code" && "$code" != "000" && "$code" != "530" ]]
}

wait_url_status() {
  # Espera a que un quick tunnel recién creado sea utilizable.
  # Imprime: ready | reachable | unreachable
  # - ready: /health/ready público devolvió 200.
  # - reachable: el edge respondió (no 000/530) pero /health/ready no dio 200 aún
  #   (típico de propagación DNS/edge lenta o arranque local lento).
  # - unreachable: no hubo respuesta utilizable en toda la ventana.
  local url="$1" i max="${TUNNEL_URL_WAIT_SECS:-45}" code reachable=0
  [[ "$max" =~ ^[0-9]+$ ]] || max=45
  for (( i = 0; i < max; i++ )); do
    code="$(public_http_code "$url" "/health/ready")"
    if [[ "$code" == "200" ]]; then
      printf 'ready'
      return 0
    fi
    if [[ "$code" != "000" && "$code" != "530" && -n "$code" ]]; then
      reachable=1
    fi
    sleep 1
  done
  if (( reachable )); then
    printf 'reachable'
  else
    printf 'unreachable'
  fi
}

cleanup_stale_files() {
  rm -f "$PID_FILE" "$URL_FILE"
}

kill_running_tunnel() {
  local pid deadline
  if is_running; then
    pid="$(cat "$PID_FILE")"
    log "Deteniendo cloudflared anterior (PID $pid)..."
    kill "$pid" 2>/dev/null || true
    deadline=$((SECONDS + 5))
    while (( SECONDS < deadline )) && kill -0 "$pid" 2>/dev/null; do
      sleep 1
    done
    if kill -0 "$pid" 2>/dev/null; then
      kill -9 "$pid" 2>/dev/null || true
    fi
  fi
  cleanup_stale_files
}

cmd_start() {
  local url=""

  if is_running; then
    url="$(read_url 2>/dev/null || true)"
    if [[ -n "$url" ]] && public_health_ok "$url"; then
      log "El túnel ya está activo y responde (PID $(cat "$PID_FILE"))."
      log "URL: $url"
      return 0
    fi

    # PID vivo pero túnel no usable: decidir si recrear.
    if [[ -z "$url" ]]; then
      warn "Hay un proceso cloudflared (PID $(cat "$PID_FILE")) pero no hay URL guardada. Se recreará."
    elif local_health_ok; then
      warn "La URL guardada ya no responde pero la API local sí. Túnel stale; se recreará."
      warn "URL anterior (muerta): $url"
    else
      # Local caído: si la URL ni siquiera conecta/resuelve, es túnel muerto/expirado.
      if ! url_looks_reachable "$url"; then
        warn "La URL guardada no responde ni resuelve (posible quick tunnel expirado). Se recreará."
        warn "URL anterior (muerta): $url"
      else
        warn "El túnel responde, pero /health/ready público no devuelve 200 y la API local tampoco."
        warn "Se conserva el proceso actual (PID $(cat "$PID_FILE")); revisa la app local."
        log "URL: $url"
        return 0
      fi
    fi

    kill_running_tunnel
  else
    # No hay proceso activo: limpiar restos stale para no propagar URL muerta.
    if [[ -f "$PID_FILE" || -f "$URL_FILE" ]]; then
      warn "No hay proceso cloudflared activo; se limpia estado stale del túnel."
      cleanup_stale_files
    fi
  fi

  command -v cloudflared >/dev/null 2>&1 || \
    err "cloudflared no está en el PATH. Instálalo desde: https://developers.cloudflare.com/cloudflare-one/connections/connect-networks/downloads/"

  local PORT pid deadline
  PORT="$(read_port)"
  mkdir -p "$RUN_DIR"
  rm -f "$URL_FILE"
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
      rm -f "$PID_FILE" "$URL_FILE"
      err "cloudflared terminó inesperadamente. Revisa: run/cloudflared.log"
    fi
    url="$(grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' "$LOG_FILE" 2>/dev/null | head -1 || true)"
    if [[ -n "$url" ]]; then
      local status
      status="$(wait_url_status "$url")"
      printf '%s\n' "$url" > "$URL_FILE"
      if [[ "$status" == "ready" ]]; then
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

      # No matar el túnel: cloudflared ya lo registró y el hostname puede tardar
      # en propagarse. Conservamos PID+URL para no dejar el sistema sin túnel.
      if [[ "$status" == "reachable" ]]; then
        warn "La URL $url ya resolvió/respondió en el edge, pero /health/ready público no devolvió 200 en la ventana."
      else
        warn "La URL $url aún no respondió públicamente (posible propagación DNS/edge lenta)."
      fi
      warn "NO se detiene cloudflared (PID $pid) ni se borra la URL: el túnel puede quedar operativo en segundos."
      warn "Comprueba con: $0 status   |   $0 url   |   curl -i ${url}/health/ready"
      printf '\n'
      printf '[tunnel] ============================================================\n'
      printf '[tunnel]   URL PÚBLICA (publicada con advertencia de propagación):\n'
      printf '[tunnel]   %s\n' "$url"
      printf '[tunnel] ============================================================\n'
      printf '[tunnel]   Portal:  %s/portal\n' "$url"
      printf '[tunnel]   Swagger: %s/docs\n' "$url"
      printf '[tunnel]   API:     %s/api/v1\n' "$url"
      printf '[tunnel]   Detener: %s stop\n' "$0"
      printf '\n'
      return 0
    fi
    sleep 1
  done

  warn "No se obtuvo URL en 30 s. El proceso sigue corriendo; revisa: run/cloudflared.log"
  warn "No se escribió run/tunnel-url.txt para evitar publicar una URL vieja."
}

cmd_stop() {
  if ! is_running; then
    log "El túnel no está activo."
    cleanup_stale_files
    return 0
  fi
  kill_running_tunnel
  log "Túnel detenido y URL eliminada."
}

cmd_status() {
  if is_running; then
    local pid url
    pid="$(cat "$PID_FILE")"
    url="$(read_url 2>/dev/null || true)"
    if [[ -n "$url" ]] && public_health_ok "$url"; then
      log "Estado: ACTIVO (PID $pid)"
      log "URL:    $url"
    elif [[ -n "$url" ]]; then
      warn "Estado: STALE (PID $pid vivo, pero la URL pública no responde)."
      warn "URL:    $url"
      warn "Ejecuta: $0 restart  (o $0 start para autocorregir)"
    else
      warn "Estado: INICIANDO/STALE (PID $pid vivo, sin URL guardada)."
      warn "Ejecuta: $0 restart"
    fi
  else
    log "Estado: INACTIVO"
    rm -f "$PID_FILE"
    if [[ -f "$URL_FILE" ]]; then
      warn "Existe run/tunnel-url.txt pero el proceso no corre (URL muerta). Eliminando."
      rm -f "$URL_FILE"
    fi
  fi
}

cmd_url() {
  local url
  if ! url="$(read_url 2>/dev/null)"; then
    err "No hay URL de túnel guardada."
  fi
  printf '%s\n' "$url"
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
  url)     cmd_url ;;
  *)
    printf 'Uso: %s {start|stop|status|restart|logs|url}\n' "$0" >&2
    exit 2
    ;;
esac
