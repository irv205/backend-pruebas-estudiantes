#!/usr/bin/env sh
# Wrapper para cloudflared: arranca el quick tunnel, espera la URL
# y la escribe en /run/tunnel-url.txt (volumen compartido con app).
set -eu

URL_FILE="/run/tunnel-url.txt"
TARGET="${TUNNEL_TARGET:-http://app:3000}"

cleanup() {
  rm -f "$URL_FILE"
}
trap cleanup EXIT INT TERM

# Limpiar URL de ejecución anterior
rm -f "$URL_FILE"

cloudflared tunnel --no-autoupdate --url "$TARGET" 2>&1 | while IFS= read -r line; do
  printf '%s\n' "$line"
  # Detectar URL cuando cloudflared la imprime
  url=$(printf '%s' "$line" | grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' || true)
  if [ -n "$url" ] && [ ! -f "$URL_FILE" ]; then
    printf '%s\n' "$url" > "$URL_FILE"
    printf '[tunnel-entrypoint] URL escrita: %s\n' "$url"
  fi
done
