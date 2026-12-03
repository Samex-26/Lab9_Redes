#!/usr/bin/env bash
# Pipeline de despliegue de PagosYA.
# Construye una imagen versionada, la publica, la despliega y la verifica con
# un smoke test. Si el smoke falla, vuelve sola a la ultima version buena
# registrada en .last-good.
#
# Uso: ./deploy.sh [tag]
#   Sin argumento usa el hash corto del commit actual.

set -Eeuo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT"

REGISTRY="${REGISTRY:-localhost:5000}"
NOMBRE="${NOMBRE:-pagosya-api}"
PUERTO="${PUERTO:-8080}"
INTENTOS="${INTENTOS:-30}"
ESPERA="${ESPERA:-0.5}"

log() { printf '[deploy] %s\n' "$*"; }
err() { printf '[deploy] ERROR: %s\n' "$*" >&2; }

elegir_tag() {
  if [[ -n "${1:-}" ]]; then
    printf '%s\n' "$1"
  elif git rev-parse --short HEAD >/dev/null 2>&1; then
    git rev-parse --short HEAD
  else
    printf 'sin-git\n'
  fi
}

ultima_buena() {
  [[ -s .last-good ]] || return 1
  tr -d '[:space:]' < .last-good
}

levantar() {
  local tag="$1"
  log "Levantando el tag ${tag}"
  TAG="$tag" docker compose up -d --remove-orphans
}

smoke() {
  local tag="$1"
  local esperado="PagosYA api ${tag}"
  local intento respuesta=""
  for ((intento = 1; intento <= INTENTOS; intento++)); do
    respuesta="$(curl -fsS --max-time 2 "http://127.0.0.1:${PUERTO}/" 2>/dev/null || true)"
    if [[ "$respuesta" == "$esperado" ]]; then
      log "Smoke OK (intento ${intento}): ${respuesta}"
      return 0
    fi
    sleep "$ESPERA"
  done
  err "smoke fallo: se esperaba '${esperado}' y respondio '${respuesta:-<nada>}'"
  return 1
}

TAG="$(elegir_tag "${1:-}")"
IMAGEN="${REGISTRY}/${NOMBRE}:${TAG}"

log "Tag de esta version: ${TAG}"
log "Construyendo ${IMAGEN}"
docker build --build-arg "APP_VERSION=${TAG}" -t "$IMAGEN" app/

log "Publicando ${IMAGEN}"
docker push "$IMAGEN"

levantar "$TAG"

if smoke "$TAG"; then
  printf '%s\n' "$TAG" > .last-good
  log "Despliegue correcto: ${TAG} (registrado en .last-good)"
  exit 0
fi

err "el despliegue de ${TAG} no paso el smoke; se intenta el rollback"
docker compose ps || true
docker compose logs --tail 30 api >&2 || true

ANTERIOR="$(ultima_buena || true)"
if [[ -n "${ANTERIOR:-}" && "$ANTERIOR" != "$TAG" ]]; then
  log "Volviendo a la ultima version buena: ${ANTERIOR}"
  levantar "$ANTERIOR"
  if smoke "$ANTERIOR"; then
    log "Rollback verificado: ${ANTERIOR}"
  else
    err "el rollback a ${ANTERIOR} tampoco responde"
  fi
else
  err "no hay una version anterior buena; no se puede volver atras"
fi

exit 1