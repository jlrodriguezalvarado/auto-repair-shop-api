#!/usr/bin/env bash
# After a healthy deploy on the Lumuscore VPS: keep current + previous pins,
# drop unused local tags, exited app containers, and extra registry tags.
# Usage: ./image-retention.sh [--dry-run]
# Never runs docker system prune. Never deletes volumes.
# Never touches Traefik, CrowdSec, Postgres, Redis, or unpinned foreign images
# that a running container still uses.
set -euo pipefail

APPS_ROOT="${APPS_ROOT:-/opt/apps}"
INFRA_ROOT="${INFRA_ROOT:-/opt/secure-docker-infrastructure}"
REGISTRY_HOST="${REGISTRY_HOST:-registry.lumuscore.com}"
MAX_REGISTRY_TAGS=3
DRY_RUN=0
DELETED_REGISTRY_MANIFESTS=0
GC_LOCK="${INFRA_ROOT}/registry/.gc.lock"

log() { echo "$@" >&2; }
die() { log "ERROR: $*"; exit 1; }

usage() {
  cat <<'EOF'
Usage: ./image-retention.sh [--dry-run]
  --dry-run  Print host images, exited containers, and registry tags that would be removed.
  (default)  Perform deletions. Then docker image prune -f (dangling only).
EOF
}

for arg in "$@"; do
  case "${arg}" in
    --dry-run) DRY_RUN=1 ;;
    -h|--help) usage; exit 0 ;;
    *) usage; die "unknown argument: ${arg}" ;;
  esac
done

read_kv() {
  local file="$1" key="$2" line=""
  [[ -f "${file}" ]] || return 1
  line="$(grep -E "^${key}=" "${file}" | tail -n1 || true)"
  [[ -n "${line}" ]] || return 1
  line="${line#"${key}"=}"
  line="${line%\"}"
  line="${line#\"}"
  line="${line%\'}"
  line="${line#\'}"
  [[ -n "${line}" ]] || return 1
  printf '%s' "${line}"
}

declare -A KEEP_REF=()
PIN_FILES=0

keep_ref() {
  local repo="$1" tag="$2"
  [[ -n "${repo}" && -n "${tag}" ]] || return 0
  KEEP_REF["${REGISTRY_HOST}/${repo}:${tag}"]=1
}

load_app_pins() {
  local dir="$1" file="$2" app="$3"
  local app_ver web_ver catch_ver view_ver wp_ver bot_ver
  [[ -f "${file}" ]] || return 1
  case "${app}" in
    home|aulalink|mechanics|pediatric)
      app_ver="$(read_kv "${file}" APP_VERSION)" || return 1
      web_ver="$(read_kv "${file}" WEB_VERSION)" || return 1
      keep_ref "${app}/api" "${app_ver}"
      keep_ref "${app}/web" "${web_ver}"
      ;;
    lumuscore)
      app_ver="$(read_kv "${file}" APP_VERSION)" || return 1
      web_ver="$(read_kv "${file}" WEB_VERSION)" || return 1
      catch_ver="$(read_kv "${file}" CATCHGROW_VERSION)" || return 1
      view_ver="$(read_kv "${file}" WEBVIEW_VERSION)" || return 1
      keep_ref "lumuscore/api" "${app_ver}"
      keep_ref "lumuscore/web" "${web_ver}"
      keep_ref "lumuscore/catchgrow" "${catch_ver}"
      keep_ref "lumuscore/webview" "${view_ver}"
      ;;
    vinum)
      wp_ver="$(read_kv "${file}" WP_VERSION)" || return 1
      app_ver="$(read_kv "${file}" APP_VERSION)" || return 1
      bot_ver="$(read_kv "${file}" CHATBOT_VERSION)" || return 1
      keep_ref "vinum/wordpress" "${wp_ver}"
      keep_ref "vinum/app" "${app_ver}"
      keep_ref "vinum/chatbot" "${bot_ver}"
      ;;
    *)
      return 0
      ;;
  esac
  PIN_FILES=$((PIN_FILES + 1))
}

load_all_pins() {
  local dir app pin prev
  for dir in "${APPS_ROOT}"/*; do
    [[ -d "${dir}" ]] || continue
    app="$(basename "${dir}")"
    pin="${dir}/.env.deploy"
    prev="${dir}/.env.deploy.previous"
    if [[ -f "${pin}" ]]; then
      if ! load_app_pins "${dir}" "${pin}" "${app}"; then
        die "unreadable current pins in ${pin}; refusing to prune"
      fi
    fi
    if [[ -f "${prev}" ]]; then
      if ! load_app_pins "${dir}" "${prev}" "${app}"; then
        die "unreadable previous pins in ${prev}; refusing to prune"
      fi
    fi
  done
  if (( PIN_FILES < 1 )); then
    die "no ${APPS_ROOT}/*/.env.deploy pins found; refusing to prune"
  fi
}

image_ids_in_use() {
  local ids=""
  ids="$(docker ps -q 2>/dev/null || true)"
  if [[ -z "${ids}" ]]; then
    return 0
  fi
  # shellcheck disable=SC2086
  docker inspect -f '{{.Image}}' ${ids} 2>/dev/null | sort -u || true
}

refs_in_use() {
  local ids=""
  ids="$(docker ps -q 2>/dev/null || true)"
  if [[ -z "${ids}" ]]; then
    return 0
  fi
  # shellcheck disable=SC2086
  docker inspect -f '{{.Config.Image}}' ${ids} 2>/dev/null | sort -u || true
}

is_image_id_in_use() {
  local id="$1" used="$2"
  grep -qx "${id}" <<<"${used}"
}

is_ref_in_use() {
  local ref="$1" used_refs="$2"
  grep -qx "${ref}" <<<"${used_refs}"
}

list_local_registry_refs() {
  # Docker on this VPS does not match reference=${REGISTRY_HOST}/* .
  docker images --no-trunc --format '{{.Repository}}:{{.Tag}} {{.ID}}' 2>/dev/null \
    | awk -v prefix="${REGISTRY_HOST}/" 'index($1, prefix) == 1 { print }' || true
}

list_local_pec4_refs() {
  docker images --no-trunc --format '{{.Repository}}:{{.Tag}} {{.ID}}' \
    --filter "reference=pec4-api:*" 2>/dev/null || true
}

should_keep_local_ref() {
  local ref="$1" id="$2" used="$3" tag
  tag="${ref##*:}"
  [[ "${tag}" != "<none>" ]] || return 1
  [[ -n "${KEEP_REF[${ref}]+x}" ]] && return 0
  if is_image_id_in_use "${id}" "${used}"; then
    return 0
  fi
  return 1
}

should_keep_pec4_ref() {
  local ref="$1" id="$2" used="$3" tag
  tag="${ref##*:}"
  [[ "${tag}" != "<none>" ]] || return 1
  [[ "${tag}" == "lumuscore" ]] && return 0
  if is_image_id_in_use "${id}" "${used}"; then
    return 0
  fi
  return 1
}

prune_exited_app_containers() {
  local line cid image
  while IFS= read -r line; do
    [[ -n "${line}" ]] || continue
    cid="${line%% *}"
    image="${line#* }"
    case "${image}" in
      "${REGISTRY_HOST}/"*|pec4-api:*)
        if (( DRY_RUN == 1 )); then
          log "DRY-RUN would remove exited container ${cid} (${image})"
        else
          log "Removing exited container ${cid} (${image})"
          docker rm "${cid}" >/dev/null
        fi
        ;;
    esac
  done < <(docker ps -a --filter status=exited --format '{{.ID}} {{.Image}}' 2>/dev/null || true)
}

remove_local_ref() {
  local ref="$1"
  if (( DRY_RUN == 1 )); then
    log "DRY-RUN would remove local image ${ref}"
  else
    log "Removing local image ${ref}"
    docker rmi "${ref}" >/dev/null || log "WARN: could not remove ${ref}"
  fi
}

prune_local_images() {
  local used line ref id
  used="$(image_ids_in_use)"
  while IFS= read -r line; do
    [[ -n "${line}" ]] || continue
    ref="${line%% *}"
    id="${line##* }"
    [[ "${ref}" == *":"* ]] || continue
    if should_keep_local_ref "${ref}" "${id}" "${used}"; then
      continue
    fi
    remove_local_ref "${ref}"
  done < <(list_local_registry_refs)
  while IFS= read -r line; do
    [[ -n "${line}" ]] || continue
    ref="${line%% *}"
    id="${line##* }"
    [[ "${ref}" == *":"* ]] || continue
    if should_keep_pec4_ref "${ref}" "${id}" "${used}"; then
      continue
    fi
    remove_local_ref "${ref}"
  done < <(list_local_pec4_refs)
  if (( DRY_RUN == 1 )); then
    log "DRY-RUN would run: docker image prune -f"
  else
    log "Pruning dangling images"
    docker image prune -f >/dev/null
  fi
}

write_registry_netrc() {
  local host="$1" out
  out="$(mktemp)"
  chmod 600 "${out}"
  if ! python3 - "${host}" "${out}" <<'PY'
import base64, json, os, sys
host, out = sys.argv[1], sys.argv[2]
path = os.path.expanduser("~/.docker/config.json")
with open(path, "r", encoding="utf-8") as fh:
    cfg = json.load(fh)
auths = cfg.get("auths") or {}
entry = auths.get(host) or auths.get(f"https://{host}") or {}
blob = entry.get("auth")
if not blob:
    sys.exit(2)
raw = base64.b64decode(blob).decode("utf-8")
user, sep, password = raw.partition(":")
if not sep:
    sys.exit(3)
with open(out, "w", encoding="utf-8") as fh:
    fh.write(f"machine {host}\nlogin {user}\npassword {password}\n")
PY
  then
    rm -f "${out}"
    return 1
  fi
  printf '%s' "${out}"
}

registry_repo_dirs() {
  local root="${INFRA_ROOT}/registry/data/docker/registry/v2/repositories"
  [[ -d "${root}" ]] || return 0
  find "${root}" -mindepth 2 -maxdepth 2 -type d -printf '%P\n' 2>/dev/null | sort
}

registry_tags_by_mtime() {
  local repo="$1" tags_dir tag
  tags_dir="${INFRA_ROOT}/registry/data/docker/registry/v2/repositories/${repo}/_manifests/tags"
  if [[ ! -d "${tags_dir}" ]]; then
    return 0
  fi
  while IFS= read -r tag; do
    [[ -n "${tag}" ]] || continue
    printf '%s\n' "${tag}"
  done < <(find "${tags_dir}" -mindepth 1 -maxdepth 1 -type d -printf '%T@ %f\n' 2>/dev/null | sort -nr | awk '{print $2}')
}

select_registry_keep_tags() {
  local repo="$1" tag kept=0 ref
  declare -A selected=()
  for ref in "${!KEEP_REF[@]}"; do
    if [[ "${ref}" == "${REGISTRY_HOST}/${repo}:"* ]]; then
      selected["${ref##*:}"]=1
    fi
  done
  kept="${#selected[@]}"
  if (( kept < MAX_REGISTRY_TAGS )); then
    while IFS= read -r tag; do
      [[ -n "${tag}" ]] || continue
      [[ -n "${selected[${tag}]+x}" ]] && continue
      selected["${tag}"]=1
      kept=$((kept + 1))
      (( kept >= MAX_REGISTRY_TAGS )) && break
    done < <(registry_tags_by_mtime "${repo}")
  fi
  for tag in "${!selected[@]}"; do
    printf '%s\n' "${tag}"
  done
}

registry_delete_tag() {
  local host="$1" netrc="$2" repo="$3" tag="$4"
  local url accept headers digest
  url="https://${host}/v2/${repo}/manifests/${tag}"
  accept="application/vnd.docker.distribution.manifest.v2+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.oci.image.manifest.v1+json,application/vnd.oci.image.index.v1+json"
  headers="$(mktemp)"
  if ! curl -fsS --netrc-file "${netrc}" -D "${headers}" -o /dev/null \
    -H "Accept: ${accept}" \
    "${url}"; then
    rm -f "${headers}"
    log "WARN: could not resolve digest for ${repo}:${tag}"
    return 1
  fi
  digest="$(grep -i '^Docker-Content-Digest:' "${headers}" | awk '{print $2}' | tr -d '\r' | tail -n1)"
  rm -f "${headers}"
  if [[ -z "${digest}" ]]; then
    log "WARN: empty digest for ${repo}:${tag}"
    return 1
  fi
  if (( DRY_RUN == 1 )); then
    log "DRY-RUN would DELETE ${repo}:${tag} (${digest})"
    DELETED_REGISTRY_MANIFESTS=$((DELETED_REGISTRY_MANIFESTS + 1))
    return 0
  fi
  log "Deleting registry tag ${repo}:${tag}"
  curl -fsS --netrc-file "${netrc}" -X DELETE \
    -H "Accept: ${accept}" \
    "https://${host}/v2/${repo}/manifests/${digest}" >/dev/null
  DELETED_REGISTRY_MANIFESTS=$((DELETED_REGISTRY_MANIFESTS + 1))
}

prune_registry_repo() {
  local host="$1" netrc="$2" repo="$3" used_refs="$4"
  local keep_file tag ref
  keep_file="$(mktemp)"
  select_registry_keep_tags "${repo}" | sort -u > "${keep_file}"
  while IFS= read -r tag; do
    [[ -n "${tag}" ]] || continue
    ref="${REGISTRY_HOST}/${repo}:${tag}"
    if grep -qx "${tag}" "${keep_file}"; then
      continue
    fi
    if is_ref_in_use "${ref}" "${used_refs}"; then
      continue
    fi
    registry_delete_tag "${host}" "${netrc}" "${repo}" "${tag}" || true
  done < <(registry_tags_by_mtime "${repo}")
  rm -f "${keep_file}"
}

run_registry_gc() {
  mkdir -p "$(dirname "${GC_LOCK}")"
  exec 9>"${GC_LOCK}"
  if ! flock -n 9; then
    die "registry GC lock busy (${GC_LOCK}); aborting GC without stopping registry"
  fi
  log "Running registry garbage-collect"
  (
    cd "${INFRA_ROOT}"
    docker compose stop registry
    docker compose run --rm --entrypoint /bin/registry registry \
      garbage-collect /etc/docker/registry/config.yml --delete-untagged
    docker compose up -d registry
  )
  flock -u 9 || true
}

prune_registry() {
  local host netrc auth_rc repo used_refs
  host="${REGISTRY_HOST}"
  set +e
  netrc="$(write_registry_netrc "${host}")"
  auth_rc=$?
  set -e
  if (( auth_rc != 0 )) || [[ -z "${netrc}" ]]; then
    die "docker credentials for ${host} not available; refusing registry prune"
  fi
  used_refs="$(refs_in_use)"
  while IFS= read -r repo; do
    [[ -n "${repo}" ]] || continue
    prune_registry_repo "${host}" "${netrc}" "${repo}" "${used_refs}"
  done < <(registry_repo_dirs)
  rm -f "${netrc}"
  if (( DELETED_REGISTRY_MANIFESTS > 0 )); then
    if (( DRY_RUN == 1 )); then
      log "DRY-RUN would run registry garbage-collect (${DELETED_REGISTRY_MANIFESTS} manifest deletes planned)"
      return 0
    fi
    run_registry_gc
  else
    log "No registry manifests deleted; skipping registry GC"
  fi
}

main() {
  log "==> Lumuscore VPS image retention (dry-run=${DRY_RUN})"
  load_all_pins
  log "Keeping pinned refs: ${!KEEP_REF[*]}"
  prune_exited_app_containers
  prune_local_images
  prune_registry
  log "==> Retention finished"
}

main
