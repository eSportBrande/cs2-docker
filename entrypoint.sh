#!/usr/bin/env bash
#
# CS2 dedicated-server entrypoint.
#
# Realises the master + scratch split (ported from the CS:GO-era docker-csgo
# image to CS2's game/ layout):
#
#   MASTER (read-only, shared, ~30GB)  ->  mounted at $CSGO_MASTER_HOST_VOLUME
#       $CSGO_MASTER_HOST_VOLUME/current -> <buildid>/   (atomic symlink from the updater)
#   SCRATCH (writable, per-server)      ->  mounted at $CSGO_SCRATCH_HOST_VOLUME
#
# We build a working tree at $HOME/server where the large, static engine + game
# content is symlinked from the read-only master and the writable bits
# (cfg, addons, logs, demos, console log) are real directories in scratch. This
# means one shared copy of the game serves every server without duplication and
# without any server being able to mutate the master.
#
# Every server binding: the operator injects CSGO_PORT (the allocated external
# port) so the game binds the same port it is reachable on — required for public
# GSLT servers.
set -euo pipefail

log() { echo "[entrypoint] $*"; }
fail() { echo "[entrypoint] ERROR: $*" >&2; exit 1; }

# ---- required inputs -------------------------------------------------------
: "${CSGO_MASTER_HOST_VOLUME:?master volume mount path is required}"
: "${CSGO_SCRATCH_HOST_VOLUME:?scratch volume mount path is required}"

# A stable per-server id for the scratch subdir. The operator sets POD_NAME via
# the downward API; fall back to hostname.
SERVER_ID="${RUSHB_SERVER_ID:-${POD_NAME:-$(hostname)}}"
[ -n "$SERVER_ID" ] || fail "could not determine SERVER_ID"

POD_BASE="$HOME/server"                       # container working tree
POD_GAME="$POD_BASE/game"                      # CS2 'game' dir the server runs from
SCRATCH_DIR="$CSGO_SCRATCH_HOST_VOLUME/$SERVER_ID"
CUSTOM_FILES_DIR="${CSGO_CUSTOM_FILES_DIR:-/usr/cs2}"

# ---- resolve the master build via the atomic 'current' symlink -------------
MASTER_CURRENT="$CSGO_MASTER_HOST_VOLUME/current"
for _ in $(seq 1 30); do
  [ -e "$MASTER_CURRENT" ] && break
  log "waiting for master 'current' symlink at $MASTER_CURRENT ..."
  sleep 2
done
[ -e "$MASTER_CURRENT" ] || fail "master 'current' not present; is the updater running on this node?"
MASTER_DIR="$(readlink -f "$MASTER_CURRENT")"
[ -d "$MASTER_DIR/game" ] || fail "master build at $MASTER_DIR has no game/ dir"
log "using master build: $MASTER_DIR"

# ---- build the working tree (symlink master, keep writable in scratch) -----
mkdir -p "$SCRATCH_DIR" "$POD_BASE"
rm -rf "$POD_GAME"
mkdir -p "$POD_GAME"

# Top-level of 'game' (core, engine ..., plus the 'csgo' content dir): the
# static engine directories are symlinked from master; 'csgo' is handled below
# because it holds both static content (maps/pak) and writable state, and 'bin'
# is handled below because the cs2 binary must be a real file (see there).
for entry in "$MASTER_DIR"/game/*; do
  name="$(basename "$entry")"
  if [ "$name" = "csgo" ] || [ "$name" = "bin" ]; then
    continue
  fi
  ln -snf "$entry" "$POD_GAME/$name"
done

# The 'bin' dir: real directories with per-file symlinks, and the cs2 binary as
# a REAL COPY (151K launcher). The engine derives its root — and thus EVERY
# write path (round backups, boot.vcfg, logs) — from realpath(/proc/self/exe).
# If the binary resolves through a symlink into the read-only master, all
# engine writes target the master and fail ("Failed to write backup_round01.txt").
# Proven with strace: symlinked exe -> writes at master; real exe -> writes in
# this tree (through the csgo symlink into the writable scratch).
mkdir -p "$POD_GAME/bin/linuxsteamrt64"
for entry in "$MASTER_DIR"/game/bin/*; do
  name="$(basename "$entry")"
  if [ "$name" = "linuxsteamrt64" ]; then
    continue
  fi
  ln -snf "$entry" "$POD_GAME/bin/$name"
done
for entry in "$MASTER_DIR"/game/bin/linuxsteamrt64/*; do
  ln -snf "$entry" "$POD_GAME/bin/linuxsteamrt64/$(basename "$entry")"
done
rm -f "$POD_GAME/bin/linuxsteamrt64/cs2"
cp "$MASTER_DIR/game/bin/linuxsteamrt64/cs2" "$POD_GAME/bin/linuxsteamrt64/cs2"
[ -f "$POD_GAME/bin/linuxsteamrt64/cs2" ] && [ ! -L "$POD_GAME/bin/linuxsteamrt64/cs2" ] \
  || fail "cs2 binary was not copied as a real file"

# The 'csgo' content dir: create a real dir in scratch, symlink static content
# from master, and keep writable subdirs (cfg/addons/logs/demos/replays) real.
POD_CSGO="$POD_GAME/csgo"
SCRATCH_CSGO="$SCRATCH_DIR/csgo"
mkdir -p "$SCRATCH_CSGO"
ln -snf "$SCRATCH_CSGO" "$POD_CSGO"

# Writable top-level entries live in scratch; everything else in master/csgo is
# symlinked read-only.
WRITABLE="cfg addons logs demos replays console.log"
is_writable() {
  for w in $WRITABLE; do [ "$1" = "$w" ] && return 0; done
  return 1
}
for entry in "$MASTER_DIR"/game/csgo/*; do
  name="$(basename "$entry")"
  if is_writable "$name"; then
    continue
  fi
  ln -snf "$entry" "$SCRATCH_CSGO/$name"
done
mkdir -p "$SCRATCH_CSGO/cfg" "$SCRATCH_CSGO/addons" "$SCRATCH_CSGO/logs" "$SCRATCH_CSGO/demos"

# gameinfo.gi must be a REAL file in the writable scratch csgo, not a symlink to
# master: Source 2 derives the mod's writable base from the real path of
# gameinfo.gi, so if it points into the read-only master, per-round backups
# (backup_roundNN.txt) and similar writes fail with "Failed to write ...". Copy
# it (removing the symlink first so we don't write through it into master).
for gi in "$MASTER_DIR"/game/csgo/gameinfo*.gi; do
  [ -e "$gi" ] || continue
  dst="$SCRATCH_CSGO/$(basename "$gi")"
  rm -f "$dst"
  cp "$gi" "$dst"
done

# Seed cfg from master (per-file symlinks so custom cfg can override) then layer
# our baked-in custom files on top without touching the master.
if [ -d "$MASTER_DIR/game/csgo/cfg" ]; then
  for cfg in "$MASTER_DIR"/game/csgo/cfg/*; do
    ln -snf "$cfg" "$SCRATCH_CSGO/cfg/$(basename "$cfg")"
  done
fi
if [ -d "$CUSTOM_FILES_DIR" ]; then
  log "syncing custom files from $CUSTOM_FILES_DIR"
  rsync -a --no-perms --no-owner --no-group "$CUSTOM_FILES_DIR"/ "$POD_CSGO"/ || true
fi

# ---- server-type setup steps (mod installs) --------------------------------
# GAAS_SETUP_STEPS is a JSON list the operator injects from the game template.
# Each step downloads/extracts a plugin or runs a command in the game dir,
# before the server launches. Paths in "to" are relative to the game dir; step
# strings may reference container env vars ($VAR).
run_setup_steps() {
  local steps="${GAAS_SETUP_STEPS:-}"
  [ -z "$steps" ] && return 0
  command -v jq >/dev/null || fail "GAAS_SETUP_STEPS set but jq is not installed"
  local n i dl ex rn to tmp
  n=$(printf '%s' "$steps" | jq 'length')
  log "running $n setup step(s)"
  for ((i = 0; i < n; i++)); do
    dl=$(printf '%s' "$steps" | jq -r ".[$i].download // empty")
    ex=$(printf '%s' "$steps" | jq -r ".[$i].extract // empty")
    rn=$(printf '%s' "$steps" | jq -r ".[$i].run // empty")
    to=$(printf '%s' "$steps" | jq -r ".[$i].to // empty")
    to=$(eval echo "\"$to\"")
    if [ -n "$dl" ]; then
      dl=$(eval echo "\"$dl\"")
      log "setup[$i]: download -> $to"
      mkdir -p "$(dirname "$to")"
      curl -fSL -o "$to" "$dl"
    elif [ -n "$ex" ]; then
      ex=$(eval echo "\"$ex\"")
      log "setup[$i]: extract -> $to"
      mkdir -p "$to"
      tmp=$(mktemp)
      curl -fSL -o "$tmp" "$ex"
      case "$ex" in
        *.zip) unzip -oq "$tmp" -d "$to" ;;
        *.tar.gz | *.tgz) tar xzf "$tmp" -C "$to" ;;
        *.tar) tar xf "$tmp" -C "$to" ;;
        *) fail "setup[$i]: unknown archive type for $ex" ;;
      esac
      rm -f "$tmp"
    elif [ -n "$rn" ]; then
      log "setup[$i]: run"
      bash -c "$rn"
    fi
  done
}
( cd "$POD_GAME" && run_setup_steps )

# ---- extra cfg that survives map loads ------------------------------------
# CS2 resets all game convars on every map load and then re-runs server.cfg and
# gamemode_<mode>_server.cfg, so a +exec on the command line is wiped. When
# CSGO_EXEC_CFG names a cfg (for example "aim"), append "exec <name>" to this
# server's copy of the gamemode cfg so it is applied after every map load.
# Only the per-server scratch copy is touched, never the shared master.
if [ -n "${CSGO_EXEC_CFG:-}" ]; then
  case "$CSGO_EXEC_CFG" in
    *[!A-Za-z0-9_-]*) fail "invalid CSGO_EXEC_CFG: $CSGO_EXEC_CFG" ;;
  esac
  case "${CSGO_GAMEMODE:-0:1}" in
    0:0) GM_CFG=gamemode_casual_server.cfg ;;
    0:1) GM_CFG=gamemode_competitive_server.cfg ;;
    0:2) GM_CFG=gamemode_scrimcomp2v2_server.cfg ;;
    1:2) GM_CFG=gamemode_deathmatch_server.cfg ;;
    *)   fail "CSGO_EXEC_CFG is not supported for CSGO_GAMEMODE=$CSGO_GAMEMODE" ;;
  esac
  GM_CFG_PATH="$POD_CSGO/cfg/$GM_CFG"
  if [ -L "$GM_CFG_PATH" ]; then
    cp --remove-destination "$(readlink -f "$GM_CFG_PATH")" "$GM_CFG_PATH"
  fi
  printf '\nexec %s\n' "$CSGO_EXEC_CFG" >> "$GM_CFG_PATH"
  log "will exec $CSGO_EXEC_CFG after every map load (via $GM_CFG)"
fi

# ---- assemble the launch command -------------------------------------------
# CS2 dedicated server binary (64-bit). The exact runtime wiring (Steam Linux
# Runtime) must be validated on a real node — see README.
CS2_BIN="$POD_GAME/bin/linuxsteamrt64/cs2"
[ -x "$CS2_BIN" ] || fail "cs2 binary not found/executable at $CS2_BIN (verify CS2 install layout)"

PORT="${CSGO_PORT:-27015}"

# CSGO_GAMEMODE packs Valve's game_type and game_mode as "type:mode" (one panel
# dropdown); split it. Falls back to CSGO_GAME_TYPE/CSGO_GAME_MODE if a template
# sets those directly, else competitive (0/1).
if [ -n "${CSGO_GAMEMODE:-}" ]; then
  CSGO_GAME_TYPE="${CSGO_GAMEMODE%%:*}"
  CSGO_GAME_MODE="${CSGO_GAMEMODE##*:}"
fi

# Minimal Source RCON client over bash /dev/tcp (the image has no rcon tool).
# Packet: int32 size, int32 id, int32 type, body, 0x00, 0x00 (little endian);
# type 3 = auth, type 2 = exec command. Prints the printable part of the reply.
le32() { printf "$(printf '\\x%02x\\x%02x\\x%02x\\x%02x' $(($1 & 255)) $((($1 >> 8) & 255)) $((($1 >> 16) & 255)) $((($1 >> 24) & 255)))"; }
rcon_packet() { le32 $((${#3} + 10)); le32 "$1"; le32 "$2"; printf '%s\0\0' "$3"; }
rcon_send() {
  local host="$1" port="$2" pass="$3" cmd="$4"
  exec 3<>"/dev/tcp/$host/$port" || return 1
  { rcon_packet 1 3 "$pass"; rcon_packet 2 2 "$cmd"; } >&3
  # timeout always ends this read (the server keeps the socket open) and exits 124.
  timeout 3 cat <&3 | tr -c '[:print:]\n' ' ' || true
  exec 3>&-
}

# Switch a freshly booted server to a workshop map. CS2 only brings Steam up
# while loading its first map, so +host_workshop_map on the command line hangs
# before Steam is ready (verified: the server stalls after "execing"). Boot on an
# official map instead, wait until that map is active, then send
# host_workshop_map over RCON, the same way lo3 switches maps.
workshop_switch() {
  local id="$1" i out
  set +e
  for i in $(seq 1 120); do
    out="$(rcon_send 127.0.0.1 "$PORT" "$CSGO_RCON_PASSWORD" status 2>/dev/null)" || out=""
    case "$out" in *spawngroup*) break ;; esac
    sleep 3
  done
  log "switching to workshop map $id"
  rcon_send 127.0.0.1 "$PORT" "$CSGO_RCON_PASSWORD" "host_workshop_map $id" > /dev/null 2>&1 \
    || log "workshop switch failed: could not reach RCON"
}

# CSGO_MAP is either an official map name (de_dust2) or a workshop map, written
# as "ws:<id>", "workshop/<id>[/name]" or a bare numeric workshop id.
MAP="${CSGO_MAP:-de_dust2}"
WORKSHOP_ID=""
case "$MAP" in
  ws:*)        WORKSHOP_ID="${MAP#ws:}" ;;
  workshop/*)  WORKSHOP_ID="${MAP#workshop/}"; WORKSHOP_ID="${WORKSHOP_ID%%/*}" ;;
  *[!0-9]* | "") ;;
  *)           WORKSHOP_ID="$MAP" ;;
esac
if [ -n "$WORKSHOP_ID" ]; then
  case "$WORKSHOP_ID" in
    *[!0-9]* | "") fail "invalid workshop map id in CSGO_MAP: $MAP" ;;
  esac
  MAP_ARGS=( +map "${CSGO_WORKSHOP_BOOT_MAP:-de_dust2}" )
  MAP_DESC="workshop $WORKSHOP_ID (booting on ${CSGO_WORKSHOP_BOOT_MAP:-de_dust2})"
else
  MAP_ARGS=( +map "$MAP" )
  MAP_DESC="$MAP"
fi

args=(
  -dedicated -console -usercon
  +ip "${CSGO_IP:-0.0.0.0}"
  -port "$PORT"
  +game_type "${CSGO_GAME_TYPE:-0}"
  +game_mode "${CSGO_GAME_MODE:-1}"
  "${MAP_ARGS[@]}"
)
[ -n "${CSGO_MAX_PLAYERS:-}" ] && args+=( +sv_visiblemaxplayers "$CSGO_MAX_PLAYERS" )
[ -n "${CSGO_HOSTNAME:-}" ]    && args+=( +hostname "$CSGO_HOSTNAME" )
# Join password (sv_password); empty/unset leaves the server open.
[ -n "${CSGO_PASSWORD:-}" ]    && args+=( +sv_password "$CSGO_PASSWORD" )

# GSLT registers the server under a persistent Steam game-server account;
# without one we log in anonymously. Do NOT force +sv_lan 1 here: server.cfg
# sets sv_lan 0, and flipping sv_lan mid-first-spawn makes the engine drop its
# game UDP socket — a deaf server (status: spawn 1, no udp/ip line) until a
# manual changelevel forces a clean second spawn. Verified 2026-07-06.
if [ -n "${CSGO_GSLT:-}" ]; then
  args+=( +sv_setsteamaccount "$CSGO_GSLT" )
else
  log "no CSGO_GSLT set -> anonymous game server account"
fi

# RCON: drive the password ONLY from env (never from a cfg that hardcodes it).
args+=( +rcon_password "${CSGO_RCON_PASSWORD:?RCON password required}" )

# GOTV.
if [ "${CSGO_TV_ENABLE:-false}" = "true" ]; then
  args+=( +tv_enable 1 +tv_port "${CSGO_TV_PORT:-27020}" )
fi

# Free-form passthrough.
# shellcheck disable=SC2206
[ -n "${CSGO_PARAMS:-}" ] && args+=( ${CSGO_PARAMS} )

# CS2's server module (game/csgo/bin/linuxsteamrt64/libserver.so) depends on
# engine libs like libv8.so that live in game/bin/linuxsteamrt64 — a different
# directory not on libserver.so's RUNPATH. Launching the binary directly (rather
# than via CS2's own launcher) means we must put those dirs on the loader path,
# or startup dies with "libserver.so: libv8.so: cannot open shared object file".
export LD_LIBRARY_PATH="$POD_GAME/bin/linuxsteamrt64:$POD_GAME/csgo/bin/linuxsteamrt64${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

cd "$POD_GAME"
log "launching cs2 on port $PORT (map $MAP_DESC)"
# Runs in the background and keeps going after exec replaces this shell.
[ -n "$WORKSHOP_ID" ] && { workshop_switch "$WORKSHOP_ID" & }
exec "$CS2_BIN" "${args[@]}"
