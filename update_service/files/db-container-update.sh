#!/usr/bin/env bash
# ============================================================
# db-container-update — weekly patch/minor updates of the
# Postgres and Redis containers behind Authentik and Paperless.
#
# 0. Backup of ALL stacks before any change (also with --only):
#    pg_dumpall + Redis RDB snapshot to $BACKUP_ROOT/<ts>/<stack>/.
#    Any backup failure aborts the run before anything is updated.
# Then per stack (one at a time):
#   1. Preflight: tag must be pinned to a major (e.g. postgres:16-alpine),
#      running container must match the compose config hash (no drift),
#      compare local digest with the registry digest.
#   2. (backup already taken in step 0)
#   3. Pull + recreate one service at a time, health/version checks.
#   4. App checks (Authentik ready endpoint, Paperless DB+Redis check).
#   5. On failure: retag the previous image, recreate, restore Redis RDB
#      if needed, and report DOWN to Uptime Kuma.
# Newer major versions are only reported, never applied.
#
# NOTE: process_stack runs in an `||` context, where bash ignores set -e,
# so every command that matters is checked explicitly.
# ============================================================
set -Eeuo pipefail

CONF=${DB_UPDATE_CONF:-/etc/db-container-update/db-container-update.conf}
DRY_RUN=0
PUSH=""
ONLY=""
ONLY_SERVICE=""
ALLOW_DRIFT=0
FORCE_RECREATE=0
SIMULATE=""

usage() {
  cat <<'EOF'
Usage: db-container-update [options]
  --dry-run                 Read-only: report what would be updated, test that dumps work
  --only STACK              Only update one stack (all stacks are still backed up first)
  --service SERVICE         With --only: only update/recreate this compose service
  --push / --no-push        Force/skip the Uptime Kuma push (dry-run defaults to no push)
  --allow-config-drift      Accept a compose config hash mismatch (manual runs only)
  --force-recreate          Recreate services even if the image is current (tests rollback)
  --simulate-failure STAGE  STAGE=preflight (fail before changes) or
                            STAGE=healthcheck (fail app checks after recreate -> rollback)
EOF
}

while (($#)); do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --only) ONLY=$2; shift ;;
    --service) ONLY_SERVICE=$2; shift ;;
    --push) PUSH=1 ;;
    --no-push) PUSH=0 ;;
    --allow-config-drift) ALLOW_DRIFT=1 ;;
    --force-recreate) FORCE_RECREATE=1 ;;
    --simulate-failure) SIMULATE=$2; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done
[[ -z "$PUSH" ]] && PUSH=$((1 - DRY_RUN))
[[ -n "$ONLY_SERVICE" && -z "$ONLY" ]] && { echo "--service requires --only" >&2; exit 2; }
case "$SIMULATE" in ""|preflight|healthcheck) ;; *) echo "Invalid --simulate-failure" >&2; exit 2 ;; esac

# shellcheck source=/dev/null
source "$CONF"
KUMA_PUSH_URL=""
# shellcheck source=/dev/null
[[ -r "${KUMA_ENV:-}" ]] && source "$KUMA_ENV"

TS=$(date -u +%Y%m%dT%H%M%SZ)
RUN_DIR="$BACKUP_ROOT/$TS"
LOG_FILE=/dev/null
PUSHED=0
REPORTED=0
FAILED=0
LAST_ERR=""
SUMMARY=()
MANUAL=()
UPDATED=()
declare -A REF=() KIND=()

log() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*" | tee -a "$LOG_FILE"; }

push() {
  local status=$1 msg=$2
  if [[ "$PUSH" != 1 ]]; then log "Kuma push skipped ($status): $msg"; return 0; fi
  if [[ -z "$KUMA_PUSH_URL" ]]; then log "ERROR: KUMA_PUSH_URL not configured, no alert sent"; return 0; fi
  if curl -fsS -m 20 --retry 3 --retry-delay 5 -o /dev/null -G "$KUMA_PUSH_URL" \
      --data-urlencode "status=$status" --data-urlencode "msg=${msg:0:400}" --data-urlencode "ping="; then
    PUSHED=1; log "Kuma push sent ($status)"
  else
    log "WARN: Kuma push failed"
  fi
}

on_exit() {
  local rc=$?
  if ((rc != 0 && PUSHED == 0 && REPORTED == 0)); then
    push down "db-container-update aborted rc=$rc ${LAST_ERR}"
  fi
}
trap 'LAST_ERR="line $LINENO: $BASH_COMMAND"' ERR
trap on_exit EXIT

fail() { log "ERROR: $*"; FAILED=1; SUMMARY+=("FAIL $*"); }

compose() {
  local stack=$1; shift
  docker compose --project-directory "${COMPOSE_DIR[$stack]}" "$@"
}
container_of() { compose "$1" ps -a -q "$2" 2>/dev/null | head -n1; }
short() { local d=${1#sha256:}; echo "${d:0:12}"; }

# Docker Hub API path (namespace/name) for a docker.io repo, empty for other registries.
hub_repo() {
  local r=${1#docker.io/}
  [[ "$r" == *.*/* || "$r" == *:*/* ]] && return 0
  [[ "$r" == */* ]] && echo "$r" || echo "library/$r"
}

# Index digest of repo:tag. Docker Hub API first (not counted against the
# anonymous registry pull limit), then the registry via buildx. Retries.
remote_digest() {  # repo tag
  local repo=$1 tag=$2 hub d attempt
  hub=$(hub_repo "$repo")
  for attempt in $(seq 1 "$LOOKUP_ATTEMPTS"); do
    d=""
    [[ -n "$hub" ]] && d=$(curl -fsS -m 30 "https://hub.docker.com/v2/repositories/$hub/tags/$tag" 2>/dev/null | jq -r '.digest // empty' 2>/dev/null || true)
    [[ "$d" == sha256:* ]] || d=$(docker buildx imagetools inspect "$repo:$tag" --format '{{.Manifest.Digest}}' 2>/dev/null || true)
    [[ "$d" == sha256:* ]] && { echo "$d"; return 0; }
    log "registry lookup $repo:$tag failed (attempt $attempt/$LOOKUP_ATTEMPTS)" >&2
    ((attempt < LOOKUP_ATTEMPTS)) && sleep "$LOOKUP_RETRY_SLEEP"
  done
  return 1
}

image_version() {  # ctr kind
  if [[ "$2" == pg ]]; then
    docker exec "$1" postgres --version | awk '{print $3}'
  else
    docker exec "$1" redis-server --version | sed -E 's/.*v=([0-9.]+).*/\1/'
  fi
}

wait_healthy() {  # ctr timeout
  local ctr=$1 timeout=${2:-300} waited=0 st=""
  while ((waited < timeout)); do
    st=$(docker inspect -f '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$ctr" 2>/dev/null || echo "missing")
    case "$st" in
      "running healthy"|"running none") return 0 ;;
    esac
    sleep 5; waited=$((waited + 5))
  done
  log "container $ctr not healthy after ${timeout}s (state: $st)"
  return 1
}

service_check() {  # ctr kind
  if [[ "$2" == pg ]]; then
    [[ "$(docker exec "$1" sh -c 'pg_isready -q -U "$POSTGRES_USER" -d "$POSTGRES_DB" && psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -tAc "select 1"')" == 1 ]]
  else
    [[ "$(docker exec "$1" redis-cli ping)" == PONG ]]
  fi
}

app_checks() {  # stack
  local stack=$1 c url i code=""
  for c in ${APP_CONTAINERS[$stack]:-}; do
    wait_healthy "$c" 300 || return 1
  done
  url=${APP_URL[$stack]:-}
  if [[ -n "$url" ]]; then
    for i in $(seq 1 30); do
      code=$(curl -s -o /dev/null -m 10 -w '%{http_code}' "$url" || true)
      [[ "$code" == 200 ]] && break
      sleep 10
    done
    [[ "$code" == 200 ]] || { log "$stack: $url returned $code"; return 1; }
    log "$stack: $url -> 200"
  fi
  if [[ -n "${APP_CMD[$stack]:-}" ]]; then
    for i in $(seq 1 6); do
      bash -c "${APP_CMD[$stack]}" >>"$LOG_FILE" 2>&1 && break
      [[ $i == 6 ]] && { log "$stack: app command check failed"; return 1; }
      sleep 10
    done
    log "$stack: app command check OK"
  fi
  if [[ "$SIMULATE" == healthcheck ]]; then
    log "$stack: SIMULATED app check failure"
    return 1
  fi
  return 0
}

check_newer_major() {  # repo variant major label — report only, never applied
  local repo=$1 variant=$2 major=$3 label=$4 hub n latest=""
  hub=$(hub_repo "$repo")
  [[ -n "$hub" ]] || return 0
  for n in $(seq $((major + 1)) $((major + 5))); do
    [[ "$(curl -s -o /dev/null -m 20 -w '%{http_code}' "https://hub.docker.com/v2/repositories/$hub/tags/$n$variant")" == 200 ]] || break
    latest=$n
  done
  if [[ -n "$latest" ]]; then
    MANUAL+=("$label $major->$latest")
    log "$label: newer major $latest available ($repo:$latest$variant); NOT applied, needs manual migration"
  fi
}

backup_stack() {  # stack pg_ctr [redis_ctr]
  local stack=$1 pg=$2 rd=$3 dir="$RUN_DIR/$1" rdir rfile avail_kb
  avail_kb=$(df -Pk "$BACKUP_ROOT" | awk 'NR==2{print $4}')
  ((avail_kb > MIN_FREE_KB)) || { log "$stack: only ${avail_kb}KB free in $BACKUP_ROOT"; return 1; }
  install -d -m 0700 "$dir" || return 1
  docker exec "$pg" sh -c 'pg_dumpall -U "$POSTGRES_USER" --clean --if-exists' | gzip -6 >"$dir/pg_dumpall.sql.gz" \
    || { log "$stack: pg_dumpall failed"; return 1; }
  gzip -t "$dir/pg_dumpall.sql.gz" || return 1
  grep -q 'PostgreSQL database cluster dump complete' <<<"$(zcat "$dir/pg_dumpall.sql.gz" | tail -n 5)" \
    || { log "$stack: pg_dumpall incomplete"; return 1; }
  if [[ -n "$rd" ]]; then
    [[ "$(docker exec "$rd" redis-cli SAVE)" == OK ]] || { log "$stack: redis SAVE failed"; return 1; }
    rdir=$(docker exec "$rd" redis-cli --raw CONFIG GET dir | sed -n 2p)
    rfile=$(docker exec "$rd" redis-cli --raw CONFIG GET dbfilename | sed -n 2p)
    docker cp -q "$rd:$rdir/$rfile" "$dir/redis-dump.rdb" || { log "$stack: redis copy failed"; return 1; }
    [[ -s "$dir/redis-dump.rdb" ]] || { log "$stack: empty redis dump"; return 1; }
  fi
  (cd "$dir" && sha256sum ./* >SHA256SUMS) || return 1
  chmod 0600 "$dir"/*
  log "$stack: backup OK -> $dir ($(du -sh "$dir" | cut -f1))"
}

restore_redis_rdb() {  # stack svc
  local stack=$1 svc=$2 ctr src host_dir
  ctr=$(container_of "$stack" "$svc")
  src="$RUN_DIR/$stack/redis-dump.rdb"
  host_dir=$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/data"}}{{.Source}}{{end}}{{end}}' "$ctr")
  [[ -n "$host_dir" && -s "$src" ]] || { log "$stack/$svc: cannot restore RDB"; return 1; }
  compose "$stack" stop "$svc" || return 1
  cp "$host_dir/dump.rdb" "$host_dir/dump.rdb.failed-$TS" 2>/dev/null || true
  cp "$src" "$host_dir/dump.rdb" || return 1
  chown --reference="$host_dir" "$host_dir/dump.rdb" || true
  compose "$stack" start "$svc" || return 1
  log "$stack/$svc: restored RDB from $src"
}

rollback_stack() {  # stack
  local stack=$1 svc ctr ok=1 i
  FAILED=1
  if ((${#UPDATED[@]} == 0)); then
    SUMMARY+=("$stack: no containers were changed")
    return 0
  fi
  log "$stack: ROLLING BACK ${UPDATED[*]}"
  for ((i = ${#UPDATED[@]} - 1; i >= 0; i--)); do
    svc=${UPDATED[$i]}
    docker tag "$ROLLBACK_REPO:$stack-$svc-$TS" "${REF[$svc]}" || ok=0
    compose "$stack" up -d --no-deps --force-recreate "$svc" || ok=0
    ctr=$(container_of "$stack" "$svc")
    if ! { wait_healthy "$ctr" 300 && service_check "$ctr" "${KIND[$svc]}"; }; then
      if [[ "${KIND[$svc]}" == redis ]] && restore_redis_rdb "$stack" "$svc" \
          && ctr=$(container_of "$stack" "$svc") && wait_healthy "$ctr" 300 && service_check "$ctr" redis; then
        :
      else
        ok=0; log "$stack/$svc: rollback did not become healthy"
      fi
    fi
    log "$stack/$svc: now on image $(short "$(docker inspect -f '{{.Image}}' "$ctr" 2>/dev/null)")"
  done
  if ((ok)) && SIMULATE="" app_checks "$stack"; then
    SUMMARY+=("$stack ROLLED BACK to previous images, apps OK")
  else
    SUMMARY+=("$stack ROLLBACK FAILED - manual action needed")
  fi
  FAILED=1
}

cleanup_rollback_tags() {  # stack svc — keep only the newest rollback tag per service
  local stack=$1 svc=$2 t
  docker image ls --format '{{.Repository}}:{{.Tag}}' "$ROLLBACK_REPO" \
    | grep -E ":$stack-$svc-[0-9TZ]+$" | sort -r | tail -n +2 \
    | while read -r t; do docker rmi "$t" >/dev/null && log "removed old rollback image $t"; done
}

# Back up every configured stack before any container is touched, so that a
# pre-update snapshot of both databases and both Redis instances always exists.
backup_all_stacks() {
  local stack pg rd bytes
  for stack in $STACKS; do
    pg=$(container_of "$stack" "${PG_SERVICE[$stack]}")
    [[ -n "$pg" ]] || { fail "$stack: backup: postgres container not found"; return 1; }
    rd=""
    if [[ -n "${REDIS_SERVICE[$stack]:-}" ]]; then
      rd=$(container_of "$stack" "${REDIS_SERVICE[$stack]}")
      [[ -n "$rd" ]] || { fail "$stack: backup: redis container not found"; return 1; }
    fi
    if ((DRY_RUN)); then
      bytes=$(docker exec "$pg" sh -c 'pg_dumpall -U "$POSTGRES_USER" --clean --if-exists' | wc -c)
      ((bytes > 1000)) || { fail "$stack: test pg_dumpall produced only $bytes bytes"; return 1; }
      log "$stack: dry-run: pg_dumpall OK ($bytes bytes)${rd:+, redis $(docker exec "$rd" redis-cli ping)}"
    else
      backup_stack "$stack" "$pg" "$rd" || { fail "$stack: backup failed, nothing changed"; return 1; }
    fi
  done
}

process_stack() {
  local stack=$1 svc ctr ref img remote major variant repo want have newver needs_any=0 changes=()
  local -A OLD=() OLDVER=() NEEDS=() TAG=()
  REF=() KIND=() UPDATED=()
  local services=()
  if [[ -n "${REDIS_SERVICE[$stack]:-}" ]]; then
    services+=("${REDIS_SERVICE[$stack]}")
    KIND[${REDIS_SERVICE[$stack]}]=redis
  fi
  services+=("${PG_SERVICE[$stack]}")
  KIND[${PG_SERVICE[$stack]}]=pg

  log "=== stack $stack ==="
  for svc in "${services[@]}"; do
    ctr=$(container_of "$stack" "$svc")
    [[ -n "$ctr" ]] || { fail "$stack/$svc: container not found"; return 1; }
    ref=$(compose "$stack" config --format json 2>/dev/null | jq -r --arg s "$svc" '.services[$s].image')
    REF[$svc]=$ref
    if [[ ! "$ref" =~ ^([^@]+):([0-9]+)(-[A-Za-z0-9._-]+)?$ ]]; then
      fail "$stack/$svc: image '$ref' is not pinned to a major tag"; return 1
    fi
    repo=${BASH_REMATCH[1]} major=${BASH_REMATCH[2]} variant=${BASH_REMATCH[3]}
    TAG[$svc]="$major$variant"
    want=$(compose "$stack" config --hash "$svc" 2>/dev/null | awk '{print $2}')
    have=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.config-hash"}}' "$ctr")
    if [[ -z "$want" || "$want" != "$have" ]]; then
      if ((ALLOW_DRIFT)); then log "$stack/$svc: config drift accepted (--allow-config-drift)"
      else fail "$stack/$svc: compose config differs from running container (drift), manual review"; return 1; fi
    fi
    OLD[$svc]=$(docker inspect -f '{{.Image}}' "$ctr")
    OLDVER[$svc]=$(image_version "$ctr" "${KIND[$svc]}")
    remote=$(remote_digest "$repo" "${TAG[$svc]}") || { fail "$stack/$svc: registry lookup failed for $ref"; return 1; }
    if [[ -n "$ONLY_SERVICE" && "$svc" != "$ONLY_SERVICE" ]]; then
      NEEDS[$svc]=0
      log "$stack/$svc: skipped (--service $ONLY_SERVICE)"
    elif ((!FORCE_RECREATE)) && grep -q "@$remote$" <<<"$(docker image inspect -f '{{range .RepoDigests}}{{println .}}{{end}}' "${OLD[$svc]}")"; then
      NEEDS[$svc]=0
      log "$stack/$svc: $ref ${OLDVER[$svc]} ($(short "${OLD[$svc]}")) is current (registry $(short "$remote"))"
    else
      NEEDS[$svc]=1; needs_any=1
      log "$stack/$svc: $ref ${OLDVER[$svc]} ($(short "${OLD[$svc]}")) -> registry $(short "$remote"): UPDATE"
    fi
    check_newer_major "$repo" "$variant" "$major" "$stack/$svc"
  done

  if [[ "$SIMULATE" == preflight ]]; then fail "$stack: SIMULATED preflight failure"; return 1; fi

  if ((DRY_RUN)); then
    if ((needs_any)); then SUMMARY+=("$stack would update"); else SUMMARY+=("$stack up to date"); fi
    return 0
  fi

  if ((!needs_any)); then
    SUMMARY+=("$stack up to date")
    return 0
  fi

  for svc in "${services[@]}"; do
    ((NEEDS[$svc])) || continue
    if ((!FORCE_RECREATE)) || ! docker image inspect "${REF[$svc]}" >/dev/null 2>&1; then
      local attempt pulled=0
      for attempt in $(seq 1 "$LOOKUP_ATTEMPTS"); do
        compose "$stack" pull --quiet "$svc" && { pulled=1; break; }
        log "$stack/$svc: pull failed (attempt $attempt/$LOOKUP_ATTEMPTS)"
        ((attempt < LOOKUP_ATTEMPTS)) && sleep "$LOOKUP_RETRY_SLEEP"
      done
      ((pulled)) || { fail "$stack/$svc: pull failed"; rollback_stack "$stack"; return 1; }
    fi
    img=$(docker image inspect -f '{{.Id}}' "${REF[$svc]}" 2>/dev/null || true)
    [[ -n "$img" ]] || { fail "$stack/$svc: pulled image not found"; rollback_stack "$stack"; return 1; }
    if [[ "$img" == "${OLD[$svc]}" ]] && ((!FORCE_RECREATE)); then
      log "$stack/$svc: image unchanged after pull"; continue
    fi
    docker tag "${OLD[$svc]}" "$ROLLBACK_REPO:$stack-$svc-$TS" \
      || { fail "$stack/$svc: could not tag rollback image"; rollback_stack "$stack"; return 1; }
    UPDATED+=("$svc")
    local recreate=()
    ((FORCE_RECREATE)) && recreate=(--force-recreate)
    if ! compose "$stack" up -d --no-deps "${recreate[@]}" "$svc"; then
      fail "$stack/$svc: compose up failed"; rollback_stack "$stack"; return 1
    fi
    ctr=$(container_of "$stack" "$svc")
    if ! wait_healthy "$ctr" 300 || ! service_check "$ctr" "${KIND[$svc]}"; then
      fail "$stack/$svc: unhealthy after update"; rollback_stack "$stack"; return 1
    fi
    newver=$(image_version "$ctr" "${KIND[$svc]}")
    if [[ -z "$newver" || "${newver%%.*}" != "${OLDVER[$svc]%%.*}" ]]; then
      fail "$stack/$svc: major changed ${OLDVER[$svc]} -> $newver"; rollback_stack "$stack"; return 1
    fi
    changes+=("$svc ${OLDVER[$svc]}@$(short "${OLD[$svc]}")->$newver@$(short "$img")")
    log "$stack/$svc: updated ${OLDVER[$svc]} -> $newver"
  done

  if ((${#UPDATED[@]})) && ! app_checks "$stack"; then
    fail "$stack: app checks failed after update"; rollback_stack "$stack"; return 1
  fi
  for svc in "${UPDATED[@]}"; do cleanup_rollback_tags "$stack" "$svc"; done
  if ((${#changes[@]})); then SUMMARY+=("$stack: ${changes[*]}"); else SUMMARY+=("$stack up to date"); fi
}

main() {
  cd /
  exec 9>/run/lock/db-container-update.lock
  flock -n 9 || { log "another run is active"; exit 1; }
  docker info >/dev/null
  if ((!DRY_RUN)); then
    install -d -m 0700 "$BACKUP_ROOT" "$RUN_DIR"
    LOG_FILE="$RUN_DIR/run.log"
  fi
  log "db-container-update start ts=$TS dry_run=$DRY_RUN simulate=${SIMULATE:-none} force_recreate=$FORCE_RECREATE"

  local stack
  log "=== backup of all stacks ($STACKS) ==="
  if backup_all_stacks; then
    for stack in $STACKS; do
      [[ -n "$ONLY" && "$stack" != "$ONLY" ]] && continue
      process_stack "$stack" || { log "stopping after failure in $stack"; break; }
    done
  else
    log "backup failed, no stack was updated"
  fi

  if ((!DRY_RUN && !FAILED)); then
    find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d -name '20*Z' | sort -r | tail -n +$((MIN_KEEP + 1)) \
      | while read -r d; do
          if [[ -n "$(find "$d" -maxdepth 0 -mtime +"$RETENTION_DAYS")" ]]; then rm -rf -- "$d"; log "retention: removed $d"; fi
        done
  fi

  local msg="${SUMMARY[*]}"
  ((${#MANUAL[@]})) && msg+=" | MANUAL major upgrade available: ${MANUAL[*]}"
  ((DRY_RUN)) && msg="[dry-run] $msg"
  [[ -n "$SIMULATE" ]] && msg="[simulated $SIMULATE failure] $msg"
  log "RESULT: $( ((FAILED)) && echo FAIL || echo OK ) $msg"
  REPORTED=1
  if ((FAILED)); then push down "$msg"; exit 1; fi
  push up "$msg"
}

main
