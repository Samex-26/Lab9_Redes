# Reto · Pipeline en GitHub Actions — Entregable

Repositorio: https://github.com/Samex-26/Lab9_Redes

## 1. Archivos propios (distintos de la referencia)

- `.github/workflows/deploy.yml`: usa `docker/setup-buildx-action` +
  `docker/build-push-action` para construir **sin publicar** (`load: true`,
  `push: false`), arranca el contenedor, valida la **versión exacta** y recién
  entonces hace `docker push`. Además tiene `workflow_dispatch` y un
  `concurrency` propio.
- `deploy.sh`: está organizado en funciones (`elegir_tag`, `ultima_buena`,
  `levantar`, `smoke`), permite configurar `REGISTRY`, `NOMBRE`, `PUERTO`,
  `INTENTOS` y `ESPERA` por variables de entorno, valida la versión exacta y
  **verifica el rollback** antes de salir con código 1.
- `compose.yml`: usa la sintaxis larga de `ports` (`target` / `published`).

## 2. `.github/workflows/deploy.yml`

```yaml
name: deploy

on:
  push:
    branches:
      - main
  workflow_dispatch:

concurrency:
  group: deploy-main
  cancel-in-progress: true

permissions:
  contents: read
  packages: write

env:
  REGISTRO: ghcr.io
  REPO_IMAGEN: pagosya-api
  PUERTO: 8080

jobs:
  desplegar:
    name: construir, probar y publicar
    runs-on: ubuntu-latest
    steps:
      - name: Descargar el repositorio
        uses: actions/checkout@v4

      - name: Calcular tag e imagen
        id: meta
        run: |
          tag="$(git rev-parse --short=7 HEAD)"
          imagen="${REGISTRO}/${GITHUB_REPOSITORY_OWNER,,}/${REPO_IMAGEN}"
          echo "tag=${tag}" >> "$GITHUB_OUTPUT"
          echo "imagen=${imagen}" >> "$GITHUB_OUTPUT"
          echo "Version: ${tag} -> ${imagen}:${tag}"

      - name: Preparar Docker Buildx
        uses: docker/setup-buildx-action@v3

      - name: Iniciar sesion en GHCR
        uses: docker/login-action@v3
        with:
          registry: ${{ env.REGISTRO }}
          username: ${{ github.actor }}
          password: ${{ secrets.GITHUB_TOKEN }}

      - name: Construir la imagen sin publicarla
        uses: docker/build-push-action@v6
        with:
          context: app
          load: true
          push: false
          build-args: |
            APP_VERSION=${{ steps.meta.outputs.tag }}
          tags: ${{ steps.meta.outputs.imagen }}:${{ steps.meta.outputs.tag }}
          cache-from: type=gha
          cache-to: type=gha,mode=max

      - name: Arrancar el contenedor
        run: |
          docker run -d --name pagosya-smoke \
            --publish "${PUERTO}:8000" \
            "${{ steps.meta.outputs.imagen }}:${{ steps.meta.outputs.tag }}"

      - name: Smoke test contra el puerto publicado
        run: |
          esperado="PagosYA api ${{ steps.meta.outputs.tag }}"
          respuesta=""
          for intento in $(seq 1 20); do
            respuesta="$(curl -fsS --max-time 2 "http://localhost:${PUERTO}/" 2>/dev/null || true)"
            if [ "${respuesta}" = "${esperado}" ]; then
              echo "Smoke OK: ${respuesta}"
              exit 0
            fi
            sleep 1
          done
          echo "Smoke FALLO tras ${intento} intentos. Esperado: '${esperado}'. Recibido: '${respuesta:-<sin respuesta>}'" >&2
          docker logs pagosya-smoke >&2 || true
          exit 1

      - name: Publicar la imagen aprobada
        run: docker push "${{ steps.meta.outputs.imagen }}:${{ steps.meta.outputs.tag }}"
```

## 3. `deploy.sh`

```bash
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
```

## 4. Ejecución en VERDE

Después de subir el workflow nuevo a `main`, la pestaña **Actions** crea una
ejecución en verde. Pega aquí su enlace:

`________________________________________`

Debe mostrar todos los pasos en verde, incluido
`Publicar la imagen aprobada`.

## 5. Ejecución en ROJO (cómo generarla)

La idea es la del laboratorio: romper el puerto interno (`8000` → `9000`). El
contenedor arranca, pero se publica `8080:8000` y la app escucha en `9000`, así
que el `curl` del smoke falla y el job queda en rojo.

En PowerShell, desde la carpeta del repo:

```powershell
# 1) romper el puerto interno
(Get-Content app/app.py) -replace '8000','9000' | Set-Content app/app.py
git add app/app.py
git commit -m "rompo el puerto interno para probar el smoke"
git push
```

Espera a que la ejecución **termine en rojo** en Actions y copia su enlace.
Luego regresa a la versión buena:

```powershell
# 2) deshacer el commit que rompió el puerto (genera otra ejecución en verde)
git revert --no-edit HEAD
git push
```

> No hagas el `revert` mientras el rojo siga corriendo: `cancel-in-progress: true`
> lo cancelaría y quedaría como *cancelled*, no como *failure*.

Enlace de la ejecución en rojo: `________________________________________`

En la ejecución roja deben verse:
- `Smoke test contra el puerto publicado` en rojo con `Smoke FALLO ...`.
- `Publicar la imagen aprobada` **omitido** (no se publicó la imagen mala).
- El job completo en rojo, así el commit queda marcado.

## 6. Una línea por cada TODO (qué puse y por qué)

- **Evento y rama**: `on.push.branches: [main]` dispara el pipeline con cada
  push a `main`, igual que el merge del viernes. Añadí `workflow_dispatch` para
  poder lanzarlo a mano. `concurrency: group: deploy-main` con
  `cancel-in-progress: true` evita que dos despliegues corran a la vez.
- **Login al registry**: `docker/login-action@v3` entra a `ghcr.io` con
  `username: ${{ github.actor }}` y `password: ${{ secrets.GITHUB_TOKEN }}`.
  El token lo inyecta GitHub automáticamente, no va en el archivo, y
  `permissions: packages: write` le da permiso para publicar la imagen.
- **Tag del commit**: `git rev-parse --short=7 HEAD` obtiene el hash y lo
  recorta a 7 caracteres; lo guardo en `$GITHUB_OUTPUT` y lo uso como
  `APP_VERSION` al construir, para que la imagen quede versionada.
- **Construir, arrancar y esperar**: `docker/setup-buildx-action` prepara el
  builder; `docker/build-push-action` construye con `load: true` y
  `push: false`; `docker run -p 8080:8000` publica el puerto y el bucle de
  `curl` reintenta hasta que la versión esperada responde en `localhost:8080`
  (prueba el camino host:8080 → DNAT → contenedor:8000 → proceso HTTP).
- **Quedar en rojo y publicar solo si pasó**: si el smoke no ve la versión
  esperada, el paso termina con `exit 1`, el job queda rojo y el paso
  `Publicar la imagen aprobada` no se ejecuta; así la imagen mala nunca se
  publica.

## 7. Por qué GHCR y no el registry local

El runner de GitHub es una máquina efímera: no tiene tu `localhost:5000`. Por
eso el pipeline usa **GHCR** (`ghcr.io`), el registry de GitHub, y se autentica
con el `GITHUB_TOKEN` automático. En local seguimos usando `localhost:5000`.

## 8. Prueba local del `deploy.sh` (evidencia)

Probado en una copia fuera de OneDrive con Docker encendido y el registry local:

- `./deploy.sh v1` → `Smoke OK (intento 2): PagosYA api v1`, registró
  `.last-good` con `v1`.
- Se cambió `app.py` de `8000` a `9000` y se ejecutó `./deploy.sh v2` →
  `smoke fallo: se esperaba 'PagosYA api v2' y respondio '<nada>'`,
  rollback automático a `v1`, `Rollback verificado: v1` y
  `EXIT_CODE=1`.
- `curl http://localhost:8080/` → `PagosYA api v1`.
- `.last-good` quedó en `v1` (no se sobrescribió con la versión mala).

> Nota: en esta máquina Git Bash no puede escribir dentro de OneDrive
> (`No such file or directory` al crear `.last-good`). El script no tiene ese
> problema en Linux, WSL o en una carpeta normal; para probar en local, usa
> `~/pagosya-devops` o una copia fuera de OneDrive.

## 9. Checklist de entrega

- [x] `.github/workflows/deploy.yml` propio y validado con `actionlint`.
- [x] `deploy.sh` propio y probado (verde, rojo y rollback).
- [ ] Enlace a la ejecución en verde (después de subir estos archivos).
- [ ] Enlace a la ejecución en rojo.
- [x] Una línea por cada TODO explicando qué se puso y por qué.
- [ ] Confirmar que `main` quedó con `app.py` en el puerto `8000`.