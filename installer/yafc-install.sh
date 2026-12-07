#!/bin/sh
# YAFC installer: put libyafc.so in the camera's library slot on the unit, with a
# preserved copy of the unit's OWN library beside it so every other process that
# uses that slot keeps working, and publish the HMI edits as a small overlay image.
#
# RUN ON THE UNIT from the marker dispatcher:
#   sh yafc-install.sh <usb-root> <mode> <running-marker>
#
#   install    build and read back the HMI image from the unit's own QML files
#              plus YAFC's Hero icon artwork, journal the exact previous slot,
#              preserved copy, image and ownership record, write the stock copy
#              and then YAFC's library, probe the pair
#              with the loader trace on, then publish the image by one rename.
#   rehearse   the same ownership and overlay checks, mount work, image build and
#              journal; the slot is rewritten with its own current bytes and not
#              probed. Nothing is published or owned.
#   remove     put the authenticated stock library back in the slot, then delete
#              the owned preserved copy and the owned HMI image.
#   remove-hmi delete the owned HMI image only; the library is untouched.
#   recover    restore an interrupted transaction's journaled previous state, only
#              when the journal and every file authenticate; else keep the journal.
#   disable    write the runtime kill switch only; nothing under /fs/mp is touched.
#
# Nothing that this installer did not record as its own is adopted, replaced or
# deleted. Every failure after the journal is written either rolls back to the
# recorded bytes or keeps the journal and says so. A restart remounts the boot
# images; it does not undo a file write.
#
# The camera keeps running throughout: no service is stopped and no process is
# replaced. See ../docs/INSTALL.md and ../docs/RECOVERY.md.
set -eu

PATH=${PATH:+$PATH:}/proc/boot:/bin:/usr/bin:/sbin:/usr/sbin:/fs/mp/bin:/fs/mp/usr/bin:/fs/mp/sbin:/fs/mp/usr/sbin:/fs/rwdata/dev
LD_LIBRARY_PATH=/proc/boot:/lib:/lib/dll:/usr/lib:/apps/lib:/fs/mp/lib:/fs/mp/usr/lib:/fs/mp/apps/usr/lib
LC_ALL=C
export PATH LD_LIBRARY_PATH LC_ALL
unalias -a 2>/dev/null || true

USB=${1:?usage: yafc-install.sh USB MODE MARKER}
MODE=${2:?missing mode}
MARKER=${3:?missing marker}
M=$USB/yafc-payload
REPORT=$USB/yafc-install
MP=${YAFC_MP:-/fs/mp}
DATA=${YAFC_DATA:-/fs/rwdata/yafc}
BASEDEV=${YAFC_BASEDEV-}   # empty: detect_base picks the one hd partition mounted at $MP
SCRATCH=${YAFC_SCRATCH:-/fs/tmpfs/yafc-hmi}
IMGDIR=${YAFC_IMGDIR:-/fs/images}
LOGO_IMG=$IMGDIR/station_logos.img
LOGO_DIR=$MP/resources/station_logo/Logo
LOGO0=0   # 1 when the unit mounted the station logo image below $MP at the start
IMG=$IMGDIR/overlay_00--yafc.img
DEV=${YAFC_HMI_DEV:-/dev/yafchmi0}
CONFIG=$DATA/camera.conf
OWNER=$DATA/installer-owner
JOURNAL=$DATA/installer-pending
LEGACY_INTENT=
LOCK=$SCRATCH.lock
# Recorded stock build of libRCN_DiagnosticsLib.so, one radio. Any other unowned
# slot (other firmware or units) is refused until its digest is independently
# verified and added here. An existing preserved copy is never adopted.
FACTORY=af2278a253732f8f641c06c5279c3bbff48e0acdf439a11c36ddf6e440e62481
LIB=$MP/apps/usr/lib
SLOT=$LIB/libRCN_DiagnosticsLib.so
PRESERVED=$LIB/libRCN_DiagnosticsOld.so
LEGACY=$LIB/libRCN_DiagnosticsOld2.so
NEW=$M/libyafc.so
PROBE=$M/slotprobe
# Never edit these: they are the unit's own recovery path. Their checksums are
# compared before and after the mount work, on the same layer list.
RECOVERY="startup_gf.sh usb_installer.sh launch/launch_usblauncher.sh"

exists() { [ -e "$1" ] || [ -L "$1" ]; }
plain() { [ -f "$1" ] && [ ! -L "$1" ]; }
directory() { [ -d "$1" ] && [ ! -L "$1" ]; }
appendable() { ! exists "$1" || plain "$1"; }
either() { [ "$1" = "$2" ] || [ "$1" = "$3" ]; }
request_id() { case "$1" in ''|*[!0-9T-]*) return 1 ;; esac; }
sha() {
  plain "$1" || return 1
  digest=$(openssl dgst -sha256 < "$1" 2>/dev/null) || return 1
  digest=${digest##* }
  case "$digest" in ''|*[!0-9a-f]*) return 1 ;; esac
  [ "${#digest}" -eq 64 ] || return 1
  printf '%s\n' "$digest"
}
fingerprint() { if exists "$1"; then sha "$1"; else printf '%s\n' -; fi; }
sync3() { sync && sync && sync; }
sums() { for f in $RECOVERY; do cksum "$MP/scripts/$f" || return 1; done; }

# --- request and receipts ----------------------------------------------------
# The dispatcher writes a request ID into the .running marker and creates the
# per-request report directory. Every receipt line names the request, the mode
# and the stage it was written at, so an old receipt cannot pass for this one.
plain "$MARKER" || { echo "missing plain running marker" >&2; exit 3; }
REQUEST=$(cat "$MARKER") && request_id "$REQUEST" || exit 3
OUT=$REPORT/request-$REQUEST
directory "$REPORT" && directory "$OUT" || exit 3
for file in "$REPORT/install.log" "$REPORT/DONE" "$REPORT/FAILED"; do
  appendable "$file" || exit 3
done
LOG=$OUT/install.log
( umask 077; set -C; : > "$LOG" ) || exit 3
LEGACY_INTENT=$DATA/.installer-legacy.$REQUEST
# Request-specific temporary names: a stale one never blocks a later request.
BUILD=$IMGDIR/.yafc-build.$REQUEST.img
RESTORE_IMG=$IMGDIR/.yafc-restore.$REQUEST.img
TMP=$LIB/.yafc-slot.$REQUEST.new
CONFIG_TMP=$DATA/.camera.conf.$REQUEST.new
OWNER_TMP=$DATA/.installer-owner.$REQUEST.new
PHASE=request
say() {
  line="$(date -u 2>/dev/null) request=$REQUEST stage=$PHASE $*"
  printf '%s\n' "$line" >> "$LOG" || return 1
  printf '%s\n' "$line" >> "$REPORT/install.log"
}
diagnostics() ( # Isolate best-effort observations from transaction variables.
  set +e
  when=$1
  say "diagnostics $when begin" || :
  if [ "$when" = before ]; then
    id=$(sha "$0") || id=unavailable
    say "installer_sha256=$id" || :
    id=$(sha "$M/SHA256SUMS") || id=unavailable
    say "payload_manifest_sha256=$id" || :
    version=unknown
    if plain "$USB/YAFC-VERSION"; then
      version=$(awk 'NR == 1 && length($0) <= 80 && $0 ~ /^[A-Za-z0-9][A-Za-z0-9._+-]*$/ { value=$0 }
        END { if (NR == 1 && value != "") print value; else print "unknown" }' "$USB/YAFC-VERSION") || version=unknown
    fi
    say "release_version=$version" || :
    version=unknown
    if plain "$MP/Version.inf"; then
      version=$(awk '
        /^[[:space:]]*Version Number[[:space:]]*=/ {
          n++; sub(/^[^=]*=[[:space:]]*/, ""); sub(/[[:space:]]*$/, "")
          if ($0 ~ /^SYNCGen[0-9]+\.[0-9]+_[0-9]+\.[0-9]+\.[0-9]+_PRODUCT$/) value=$0
        }
        END { if (n == 1 && value != "") print value; else print "unknown" }
      ' "$MP/Version.inf") || version=unknown
    fi
    say "sync_version=$version" || :
  fi
  table=$(mount 2>/dev/null)
  rc=$?
  say "mount_snapshot=$when status=$rc base=${BASEDEV:-undetected}" || :
  if [ "$rc" = 0 ]; then
    printf '%s\n' "$table" | awk -v root="$MP" '
      $2 == "on" && ($3 == root || index($3, root "/") == 1) &&
        $0 ~ /^[A-Za-z0-9_./()=, +:-]+$/ { print }
    ' | while IFS= read -r row; do say "mount $when: $row" || :; done
  fi
  for path in "$SLOT" "$PRESERVED" "$LEGACY" "$LEGACY_INTENT" "$IMG" "$OWNER" "$JOURNAL"; do
    diag_artifact "$when" "$path"
  done
  if directory "$JOURNAL"; then
    for part in before owner.before mounts logo layers scripts seal slot old old2 image after after.new; do
      diag_artifact "$when" "$JOURNAL/$part"
    done
  fi
  if directory "$LEGACY_INTENT"; then
    for part in intent mounts logo layers scripts seal; do
      diag_artifact "$when legacy-intent" "$LEGACY_INTENT/$part"
    done
  fi
  for path in "$IMGDIR"/overlay*.img; do
    exists "$path" || continue
    case "${path##*/}" in *[!a-zA-Z0-9_.-]*) say "overlay $when: unsafe filename omitted" || : ;;
      *) diag_artifact "$when overlay" "$path" metadata ;; esac
  done
  say "diagnostics $when end" || :
)
diag_artifact() {
  kind=absent size=- hash=-
  if [ -L "$2" ]; then kind=symlink
  elif [ -f "$2" ]; then
    kind=file
    [ "${3-}" = metadata ] || hash=$(sha "$2") || hash=unavailable
  elif [ -d "$2" ]; then kind=directory
  elif exists "$2"; then kind=other
  fi
  if [ "$kind" != absent ]; then
    size=$(ls -ldn "$2" 2>/dev/null | awk 'NR == 1 && $5 ~ /^[0-9]+$/ {print $5}') || size=
    [ -n "$size" ] || size=unavailable
  fi
  say "artifact $1 path=$2 type=$kind size=$size sha256=$hash" || :
}
run_logged() {
  command_name=$1
  shift
  command_status=0
  "$@" || command_status=$?
  say "command=$command_name exit=$command_status" || :
  return "$command_status"
}
receipt() {
  ( umask 077; set -C; printf '%s\n' "request=$REQUEST mode=$MODE stage=$PHASE $2" > "$OUT/$1" ) &&
    sync && cat "$OUT/$1" >> "$REPORT/$1" && sync
}
# The optional FMods screen owns its FIFO only while this worker owns the lock.
# A foreign or stale status path is never removed or written.
SCREEN_CMD=${YAFC_SCREEN_CMD:-/fs/rwdata/dev/instutility}
SCREEN_STATUS=${YAFC_SCREEN_STATUS:-/fs/tmpfs/status}
SCREEN_LOCK=${SCREEN_STATUS}.yafc-lock
SCREEN_PID=
SCREEN_INODE=
SCREEN_WATCH_PID=
SCREEN_USB=$USB
SCREEN_WAIT=120
# Fixture overrides cannot drive the installed utility or its conventional FIFO.
case "$USB" in
  /fs/usb[0-9]*)
    case "${USB#/fs/usb}" in *[!0-9]*) SCREEN_USB= ;; esac ;;
  *)
    SCREEN_USB=
    if [ "$SCREEN_CMD" != /fs/rwdata/dev/instutility ] &&
       [ "$SCREEN_STATUS" != /fs/tmpfs/status ] && [ -n "${YAFC_SCREEN_TEST_USB-}" ]; then
      SCREEN_USB=$YAFC_SCREEN_TEST_USB
      SCREEN_WAIT=3
    fi ;;
esac
screen_stop() {
  [ -z "$SCREEN_WATCH_PID" ] || { kill "$SCREEN_WATCH_PID" 2>/dev/null || :; wait "$SCREEN_WATCH_PID" 2>/dev/null || :; SCREEN_WATCH_PID=; }
  [ -z "$SCREEN_PID" ] || { kill "$SCREEN_PID" 2>/dev/null || :; wait "$SCREEN_PID" 2>/dev/null || :; SCREEN_PID=; }
  if [ -n "$SCREEN_INODE" ] && [ -p "$SCREEN_STATUS" ] && [ ! -L "$SCREEN_STATUS" ] &&
     [ "$(ls -di "$SCREEN_STATUS" 2>/dev/null)" = "$SCREEN_INODE" ]; then
    rm -f "$SCREEN_STATUS" 2>/dev/null || :
  fi
  if [ -n "$SCREEN_INODE" ]; then
    rm -f "$SCREEN_LOCK/removed" 2>/dev/null || :
    rmdir "$SCREEN_LOCK" 2>/dev/null || :
  fi
  SCREEN_INODE=
}
screen_send() {
  [ -n "$SCREEN_PID" ] && kill -0 "$SCREEN_PID" 2>/dev/null &&
    [ -p "$SCREEN_STATUS" ] && [ ! -L "$SCREEN_STATUS" ] &&
    [ "$(ls -di "$SCREEN_STATUS" 2>/dev/null)" = "$SCREEN_INODE" ] || return 1
  ( printf '%s\n' "$1" > "$SCREEN_STATUS" ) </dev/null >/dev/null 2>&1 &
  screen_writer=$!
  screen_i=0
  while kill -0 "$screen_writer" 2>/dev/null && [ "$screen_i" -lt 3 ]; do
    sleep 1
    screen_i=$((screen_i + 1))
  done
  if kill -0 "$screen_writer" 2>/dev/null; then
    kill "$screen_writer" 2>/dev/null || :
    wait "$screen_writer" 2>/dev/null || :
    return 1
  fi
  wait "$screen_writer" 2>/dev/null
}
screen_start() {
  case "$MODE" in install|remove) ;; *) return ;; esac
  [ -n "$SCREEN_USB" ] && directory "$SCREEN_USB" && [ -x "$SCREEN_CMD" ] || return
  ( umask 077; mkdir "$SCREEN_LOCK" ) 2>/dev/null || return
  if exists "$SCREEN_STATUS"; then rmdir "$SCREEN_LOCK" 2>/dev/null || :; return; fi
  "$SCREEN_CMD" </dev/null >/dev/null 2>&1 &
  SCREEN_PID=$!
  screen_i=0
  while [ "$screen_i" -lt 5 ] && kill -0 "$SCREEN_PID" 2>/dev/null && [ ! -p "$SCREEN_STATUS" ]; do
    sleep 1
    screen_i=$((screen_i + 1))
  done
  if [ ! -p "$SCREEN_STATUS" ] || [ -L "$SCREEN_STATUS" ] || ! kill -0 "$SCREEN_PID" 2>/dev/null; then
    kill "$SCREEN_PID" 2>/dev/null || :
    wait "$SCREEN_PID" 2>/dev/null || :
    SCREEN_PID=
    rmdir "$SCREEN_LOCK" 2>/dev/null || :
    return
  fi
  SCREEN_INODE=$(ls -di "$SCREEN_STATUS" 2>/dev/null) || SCREEN_INODE=
  [ -n "$SCREEN_INODE" ] || { screen_stop; rmdir "$SCREEN_LOCK" 2>/dev/null || :; return; }
  ( while directory "$SCREEN_USB"; do sleep 1; done; : > "$SCREEN_LOCK/removed" ) </dev/null >/dev/null 2>&1 &
  SCREEN_WATCH_PID=$!
  screen_version=unknown
  if plain "$USB/YAFC-VERSION"; then
    screen_version=$(awk 'NR == 1 && length($0) <= 80 && $0 ~ /^[A-Za-z0-9][A-Za-z0-9._+-]*$/ { value=$0 }
      END { if (NR == 1 && value != "") print value; else print "unknown" }' "$USB/YAFC-VERSION") || screen_version=unknown
  fi
  screen_send "DEV Yet Another Fullscreen Camera v${screen_version} - Developed by patubergods" &&
    screen_send "PROGRESS 10" &&
    screen_send "Checking YAFC ${MODE} prerequisites. Do not remove the USB drive." || screen_stop
}
screen_progress() {
  [ -n "$SCREEN_PID" ] || return 0
  screen_send "PROGRESS $1" && screen_send "$2" || screen_stop
  return 0
}
screen_error() {
  [ -z "$SCREEN_PID" ] || screen_send "ERROR YAFC ${MODE} failed. See yafc-install/install.log on the USB stick." || :
  screen_stop
}
screen_complete() {
  [ -n "$SCREEN_PID" ] && directory "$SCREEN_USB" && [ ! -e "$SCREEN_LOCK/removed" ] || { screen_stop; return 1; }
  screen_send "PROGRESS 100" &&
    screen_send "YAFC complete. Remove the USB drive to restart SYNC." || { screen_stop; return 1; }
  cd / || { screen_stop; return 1; }
  screen_i=0
  while directory "$SCREEN_USB" && [ "$screen_i" -lt "$SCREEN_WAIT" ] && kill -0 "$SCREEN_PID" 2>/dev/null; do
    sleep 1
    screen_i=$((screen_i + 1))
  done
  if ! directory "$SCREEN_USB" && kill -0 "$SCREEN_PID" 2>/dev/null; then
    screen_send REBOOT && { sleep 3; screen_stop; return 0; }
  fi
  screen_stop
  return 1
}
# Popup remains the fallback when the optional screen cannot take over.
POPUP_TEXT=${YAFC_POPUP_TEXT:-/fs/tmpfs/yafc-popup.txt}
popup() {  # popup MESSAGE
  printf '%s\n' "$1" > "$POPUP_TEXT" 2>/dev/null || return 0
  utserviceutility popup "$POPUP_TEXT" </dev/null >/dev/null 2>&1 &
  POPUP_PID=$!
  POPUP_I=0
  while [ "$POPUP_I" -lt 5 ] && kill -0 "$POPUP_PID" 2>/dev/null; do
    sleep 1; POPUP_I=$((POPUP_I + 1))
  done
  kill "$POPUP_PID" 2>/dev/null || true
  wait "$POPUP_PID" 2>/dev/null || true
  return 0
}
popup_done() {
  case "$MODE" in
    install)    popup "YAFC installed. Restart SYNC (hold Power and Seek-Right) to finish." ;;
    rehearse)   popup "YAFC rehearsal passed. Nothing was installed." ;;
    remove|remove-hmi) popup "YAFC removed. Restart SYNC (hold Power and Seek-Right) to finish." ;;
    recover)    popup "YAFC recovery finished. Restart SYNC to finish." ;;
    disable)    popup "YAFC disabled. Restart SYNC to finish." ;;
    *)          popup "YAFC done." ;;
  esac
}
die() {
  screen_error
  diagnostics after || true
  say "FAIL: $1" || true
  receipt FAILED "$1" || true
  popup "YAFC ${MODE:-install} failed. See yafc-install/install.log on the USB stick." || true
  exit "${2:-4}"
}
ok() {
  PHASE=receipt
  diagnostics after || true
  # Consume the request before DONE: DONE never coexists with this .running marker.
  [ "$(cat "$MARKER")" = "$REQUEST" ] && rm "$MARKER" && sync ||
    die "operation verified; cannot consume this request durably"
  if [ -n "$SCREEN_PID" ] && { ! directory "$SCREEN_USB" || [ -e "$SCREEN_LOCK/removed" ]; }; then
    screen_stop
  fi
  receipt DONE "operation verified" || die "operation verified; DONE receipt not confirmed"
  say "done" || true
  trap 'screen_stop; exit 5' HUP INT TERM
  screen_complete || popup_done || true
  exit 0
}
case "$MODE" in install|rehearse|remove|remove-hmi|recover|disable) ;; *) die "unknown mode" 3 ;; esac
say "yafc $MODE started"
diagnostics before || true

check_scripts() {  # check_scripts BASELINE, taken on the same layer list
  if ! current_sums=$(sums); then
    SCRIPT_ERROR="cannot verify the recovery scripts"
  elif [ "$current_sums" != "$1" ]; then
    SCRIPT_ERROR="a recovery script changed: before [$1] after [$current_sums]"
  else
    return 0
  fi
  return 1
}

# --- disable: the kill switch only ------------------------------------------
if [ "$MODE" = disable ]; then
  PHASE=disable
  mkdir -p "$DATA" && directory "$DATA" || die "invalid runtime data directory"
  if exists "$DATA/DISABLE"; then
    plain "$DATA/DISABLE" || die "kill switch is not a regular file"
  else
    ( umask 022; set -C; printf '%s\n' "disabled by YAFC request $REQUEST" > "$DATA/DISABLE" ) ||
      die "cannot write the kill switch"
  fi
  sync && plain "$DATA/DISABLE" || die "cannot verify the kill switch"
  say "wrote $DATA/DISABLE"
  ok
fi

payload_digest() {  # payload_digest FILE [PATH UNDER yafc-payload]
  plain "$M/SHA256SUMS" || return 1
  prel=${2-}
  [ -n "$prel" ] || prel=${1##*/}
  expected=$(awk -v name="yafc-payload/$prel" '
    NF == 2 && $2 == name { count++; print $1 }
    END { if (count != 1) exit 1 }
  ' "$M/SHA256SUMS") && [ "$(sha "$1")" = "$expected" ] || return 1
  printf '%s\n' "$expected"
}

# --- mount stack ---------------------------------------------------------------
mounts_at() {  # the lines mounted exactly at $1; fails if anything is mounted below it
  table=$(mount 2>> "$LOG") || return 1
  printf '%s\n' "$table" | awk -v root="$1" '
    $2 == "on" && $3 == root { print }
    $2 == "on" && index($3, root "/") == 1 { nested = 1 }
    END { if (nested) exit 1 }
  '
}
# The one mount allowed below $MP is the stock station logo image, read-only.
mp_lines() {
  table=$(mount 2>> "$LOG") || return 1
  printf '%s\n' "$table" | awk -v root="$MP" -v dir="$LOGO_DIR" -v img="$LOGO_IMG" '
    $2 == "on" && $3 == root { print }
    $2 == "on" && $3 == dir && $1 == img && $4 == "type" && $5 == "qnx6" &&
      (NF == 5 || (NF == 6 && $6 == "(ro)")) && ++logos == 1 { next }
    $2 == "on" && index($3, root "/") == 1 { nested = 1 }
    END { if (nested) exit 1 }
  '
}
# The logo image is not an overlay layer. A mount below the layers blocks popping
# them, so it is unmounted first and mounted back last with the unit's own options.
logo_line() {
  table=$(mount 2>> "$LOG") || return 1
  printf '%s\n' "$table" | awk -v dir="$LOGO_DIR" '$2 == "on" && $3 == dir'
}
logo_unmount() {
  logo_now=$(logo_line) || return 1
  if [ -n "$logo_now" ]; then
    run_logged logo-unmount umount "$LOGO_DIR" 2>> "$LOG" && say "unmounted $LOGO_IMG" || return 1
  fi
}
logo_restore() {
  [ "$LOGO0" = 1 ] || return 0
  logo_now=$(logo_line) || return 1
  if [ -z "$logo_now" ]; then
    run_logged logo-restore mount -b -r -t qnx6 -o snapshot=0,noatime "$LOGO_IMG" "$LOGO_DIR" 2>> "$LOG" || return 1
    say "remounted $LOGO_IMG" || return 1
  fi
  logo_now=$(logo_line) && [ -n "$logo_now" ] && mp_lines >/dev/null
}
# The base is the one /dev/hdNtM partition mounted at $MP; its number differs between units.
detect_base() {
  [ -z "${YAFC_BASEDEV-}" ] || return 0
  table=$(mount 2>> "$LOG") || return 0
  BASEDEV=$(printf '%s\n' "$table" | awk -v mp="$MP" '
    $2 == "on" && $3 == mp && $1 ~ "^/dev/hd[0-9]+t[0-9]+$" { dev = $1; n++ }
    END { if (n != 1) exit 1; print dev }') || BASEDEV=
}
# Only the base device, last, and read-only image layers belong in this transaction.
validate_stack() {
  printf '%s\n' "$1" | awk -v mp="$MP" -v base="$BASEDEV" -v images="$IMGDIR/" '
    (NF != 5 && NF != 6) || $2 != "on" || $3 != mp || $4 != "type" || $5 != "qnx6" ||
      (NF == 6 && $6 != "(ro)" && $6 != "(rw)") || seen[$1]++ || found { exit 1 }
    $1 == base { found = 1; next }
    $6 == "(rw)" || index($1, images) != 1 ||
      substr($1, length(images) + 1) !~ /^overlay[A-Za-z0-9_.-]*\.img$/ { exit 1 }
    END { if (!found || NR > 33) exit 1 }
  '
}
names() { printf '%s\n' "$1" | awk '{print $1}'; }
without_own_image() { printf '%s\n' "$1" | awk -v img="$IMG" '$1 != img'; }
base_line() { printf '%s\n' "$1" | tail -n 1; }
base_only() {
  actual=$(mp_lines) && validate_stack "$actual" &&
    [ "$(names "$actual")" = "$BASEDEV" ]
}

reduce_mounts() {  # reduce_mounts EXPECTED: pop layers until only the base remains
  expected=$1
  logo_unmount || { MOUNT_ERROR="cannot unmount the station logo image $LOGO_IMG"; return 1; }
  while :; do
    actual=$(mp_lines) && [ "$actual" = "$expected" ] ||
      { MOUNT_ERROR="mount stack changed during reduction"; return 1; }
    top=${actual%% on *}
    [ "$top" != "$BASEDEV" ] || return 0
    run_logged layer-unmount umount "$MP" 2>> "$LOG" ||
      { MOUNT_ERROR="cannot unmount busy or inaccessible layer $top"; return 1; }
    expected=$(printf '%s\n' "$expected" | sed '1d')
    say "unmounted $top" || return 1
  done
}

# The mount interface inserts a layer directly above the base. Only replay when
# the current layers are an exact prefix of the wanted list: inserting a popped
# layer under a busy remaining one would reverse precedence.
prefix_names() {
  printf '%s\n' "$1" | awk -v n="$2" '
    NR <= n { print $1 } { last = $1 } END { print last }'
}
replay_mounts() {
  wanted=$1
  logo_unmount || return 1
  actual=$(mp_lines) && validate_stack "$actual" || return 1
  count=$(printf '%s\n' "$actual" | awk 'END {print NR-1}')
  [ "$(names "$actual")" = "$(prefix_names "$wanted" "$count")" ] || return 1
  while [ "$(names "$actual")" != "$(names "$wanted")" ]; do
    next_layer=$(printf '%s\n' "$wanted" | awk -v n="$count" 'NR==n+1 {print $1}')
    [ -n "$next_layer" ] && [ "$next_layer" != "$BASEDEV" ] &&
      run_logged layer-replay mount -b -r -t qnx6 -o before "$next_layer" "$MP" 2>> "$LOG" || return 1
    count=$((count + 1))
    actual=$(mp_lines) && validate_stack "$actual" &&
      [ "$(names "$actual")" = "$(prefix_names "$wanted" "$count")" ] || return 1
    say "remounted $next_layer" || return 1
  done
  logo_restore
}
# Exact order or nothing: a busy layer is reported, never forced around.
restore_stack() {
  current=$(mp_lines) && validate_stack "$current" || return 1
  [ "$current" != "$1" ] || { logo_restore; return; }
  replay_mounts "$1" && return 0
  current=$(mp_lines) && reduce_mounts "$current" && replay_mounts "$1"
}

base_write() {
  base_only || return 1
  case "$actual" in *"(rw)") return 0 ;; esac
  # The known radio omits mode flags. Only enable writes on an isolated base.
  base_dirty=1
  run_logged base-write mount -uw "$MP" 2>> "$LOG"
}
restore_base() {
  base_only || return 1
  case "$(base_line "$MOUNTS0")" in
    *"(rw)") [ "$actual" = "$(base_line "$MOUNTS0")" ] || run_logged base-write mount -uw "$MP" 2>> "$LOG" || return 1 ;;
    *) run_logged base-readonly mount -ur "$MP" 2>> "$LOG" || return 1 ;;
  esac
  base_only && [ "$actual" = "$(base_line "$MOUNTS0")" ] || return 1
  base_dirty=0
}

# --- verified writes -------------------------------------------------------------
put_verified() {  # put_verified SOURCE SHA DEST SAME_FILESYSTEM_TEMP MODE
  [ "$(sha "$1")" = "$2" ] && appendable "$3" || return 1
  ( umask 077; set -C; : > "$4" ) || return 1
  if cp "$1" "$4" && chmod "$5" "$4" && sync3 &&
     [ "$(sha "$4")" = "$2" ] && mv -f "$4" "$3"; then
    sync3 && [ "$(sha "$3")" = "$2" ]
  else
    rm -f "$4" 2>> "$LOG" || true
    return 1
  fi
}

seed_config() {
  if exists "$CONFIG"; then plain "$CONFIG"; return; fi
  defaults=$M/camera.conf
  config_sha=$(payload_digest "$defaults") || return 1
  ( umask 022; set -C; : > "$CONFIG_TMP" ) || return 1
  config_tmp_owned=1
  cp "$defaults" "$CONFIG_TMP" && [ "$(sha "$CONFIG_TMP")" = "$config_sha" ] && sync3 || return 1
  # Do not overwrite settings if they appeared since the first check.
  if ln "$CONFIG_TMP" "$CONFIG" 2>> "$LOG"; then
    sync3 && [ "$(sha "$CONFIG")" = "$config_sha" ] && say "initialized $CONFIG"
  else
    plain "$CONFIG"
  fi
}

# --- loader probe ----------------------------------------------------------------
# The USB copy is data: it runs only from RAM after its digest matches.
stage_probe() {
  cp "$PROBE" "$SCRATCH/slotprobe" && [ "$(sha "$SCRATCH/slotprobe")" = "$probe_sha" ] &&
    chmod 700 "$SCRATCH/slotprobe"
}

# The probe runs with the loader's library trace on. The trace must show the slot
# loaded from the slot path and no other copy of the pair; stdout must show the
# four imports bound, each once, to the preserved library and libscreen.
probe_installed() {
  PROBE_ERROR="the probe did not exit cleanly within 15 s"
  DL_DEBUG=libs "$SCRATCH/slotprobe" > "$OUT/probe.out" 2> "$OUT/probe.err" &
  pid=$!
  ( sleep 15; kill -9 "$pid" 2>/dev/null ) </dev/null > /dev/null 2>&1 &
  timer=$!
  result=0
  wait "$pid" || result=$?
  say "command=loader-probe exit=$result stderr=probe.err stdout=probe.out" || true
  kill "$timer" 2>/dev/null || true
  [ "$result" = 0 ] || return 1
  PROBE_ERROR="the loader trace does not show the slot loaded from $SLOT"
  awk -v slot="$SLOT" -v old="$PRESERVED" '
    index($0, "loaded from") && $NF ~ /\/libRCN_Diagnostics(Lib|Old)\.so$/ {
      if ($NF == slot) lib++
      else if ($NF != old) exit 1
    }
    END { if (!lib) exit 1 }
  ' "$OUT/probe.err" || return 1
  PROBE_ERROR="the four imports do not resolve once each to $PRESERVED and libscreen.so.1"
  awk -v old="$PRESERVED" '
    $1 == "slot" {
      fname = ""
      for (i = 3; i < NF; i++) if (index($i, "fname=") == 1) {
        if (fname != "") exit 1
        fname = substr($i, 7)
      }
      if ($2 == "diagnostics_async_base_logs" || $2 == "forensics_logworthy_async") {
        if (fname != old) exit 1
      } else if ($2 == "screen_create_window" || $2 == "screen_post_window") {
        if (fname !~ /(^|\/)libscreen\.so\.1$/) exit 1
      } else exit 1
      if ($NF != "same=yes" || seen[$2]++) exit 1
      n++
    }
    $0 == "slotprobe done" { done = 1 }
    END { if (n != 4 || !done) exit 1 }
  ' "$OUT/probe.out"
}

FAILMSG=
legacy_sha=
legacy_committed=0
RC=0
MOUNT_ERROR=
PROBE_ERROR=
SCRIPT_ERROR=
image_mounted=
image_lines=
scratch_owned=0
build_owned=0
config_tmp_owned=0
loop_starting=0
loop_pid=
journal_owned=0
before_old2=-
next_old2=-
legacy_rollback=0
recover_old2=-
base_dirty=0
MOUNTS0=
SUMS0=

# --- HMI: build the overlay from the unit's own QML plus YAFC's icons -------
# The stock QML copies are read while the mount stack is the base device only: an
# overlay on top may carry modified copies. The applier edits the staging tree,
# never the unit's files. YAFC's Hero artwork is our own file set; IconPushButton
# appends the state suffix itself. The image is built and read back under $IMGDIR,
# outside the boot overlay*.img glob, and published only by the final rename.
FRAGDIR=$M/hmi
ICONDIR=$FRAGDIR/icons
HMI_QML_FILES="fordhmi/qml/themes/ford-10P-MY20/styles/RVCPopupStyle.qml
fordhmi/qml/hmirvc/+10inchP/RVCPopup.qml
fordhmi/qml/hmisettings/driverassistance/+10inchP/RVCSettings.qml
fordhmi/qml/+10inchP/Root.qml"
ICON_ROOT=fordhmi/qml/themes/ford-10P-MY20/icons
ICON_FILES="day/50x50/parkingfeatures/icon_hero_view_active.png
day/50x50/parkingfeatures/icon_hero_view_activepressed.png
day/50x50/parkingfeatures/icon_hero_view_inactive.png
day/50x50/parkingfeatures/icon_hero_view_selected.png
day/50x50/parkingfeatures/icon_hero_view_selectedpressed.png
night/50x50/parkingfeatures/icon_hero_view_active.png
night/50x50/parkingfeatures/icon_hero_view_activepressed.png
night/50x50/parkingfeatures/icon_hero_view_inactive.png
night/50x50/parkingfeatures/icon_hero_view_selected.png
night/50x50/parkingfeatures/icon_hero_view_selectedpressed.png"
ICON_TARGETS=
for icon_rel in $ICON_FILES; do
  ICON_TARGETS="${ICON_TARGETS:+$ICON_TARGETS
}$ICON_ROOT/$icon_rel"
done
HMI_FILES="$HMI_QML_FILES
$ICON_TARGETS"
FRAGMENTS="popup-height popup-1-state popup-2-visible popup-3-top
popup-4-margin popup-5-root popup-6-items popup-7-text-anchor popup-8-text-margin
settings-1-state settings-2-rows chrome-hide-1-property chrome-hide-2-statusbar
chrome-hide-3-menubar chrome-hide-4-transient chrome-hide-5-tiles"

hmi_balanced() {  # hmi_balanced FILE: braces and brackets must balance
  awk '{
    n = length($0)
    for (i = 1; i <= n; i++) {
      c = substr($0, i, 1)
      if (c == "{") b++; else if (c == "}") b--
      else if (c == "[") k++; else if (c == "]") k--
      if (b < 0 || k < 0) exit 1
    }
  } END { if (b != 0 || k != 0) exit 1 }' "$1" 2>> "$LOG"
}

mount_image() {  # mount_image SOURCE MOUNT-ARGUMENTS...
  image_lines=$(mounts_at "$SCRATCH/mnt") && [ -z "$image_lines" ] || return 1
  image_mounted=$1
  shift
  mount "$@" >> "$LOG" 2>&1 || return 1
  image_lines=$(mounts_at "$SCRATCH/mnt") && mount_is_ours
}

mount_is_ours() {
  # The radio prints a trailing space where the mode flag would be when there is
  # none, so compare fields, never the whole line (measured on the radio
  # 2026-11-26: "… type qnx6 " is 61 chars, the constructed string 60).
  printf '%s\n' "$image_lines" | awk -v img="$image_mounted" -v dir="$SCRATCH/mnt" '
    { n++ }
    NF > 6 || $1 != img || $2 != "on" || $3 != dir || $4 != "type" || $5 != "qnx6" { bad = 1 }
    NF == 6 && $6 != "(ro)" && $6 != "(rw)" { bad = 1 }
    END { exit !(n == 1 && bad == 0) }'
}

unmount_image() {
  [ "$scratch_owned" = 1 ] || return 0
  image_lines=$(mounts_at "$SCRATCH/mnt") || return 1
  if [ -n "$image_lines" ]; then
    [ -n "$image_mounted" ] && mount_is_ours &&
      umount "$SCRATCH/mnt" >> "$LOG" 2>&1 || return 1
    image_lines=$(mounts_at "$SCRATCH/mnt") && [ -z "$image_lines" ] || return 1
  fi
  image_mounted=
}

# A different provider is a conflict even when its bytes match, or a symlink
# or non-directory ancestor prevents us from verifying what would resolve.
path_unshadowed() {
  ancestor=$1
  remainder=$2
  while [ "${remainder#*/}" != "$remainder" ]; do
    ancestor=$ancestor/${remainder%%/*}
    remainder=${remainder#*/}
    exists "$ancestor" || return 0
    directory "$ancestor" || return 1
  done
  ! exists "$ancestor/$remainder"
}

# layer_inventory inspect|hashes: sets inventory to "sha path" per other boot
# overlay. inspect also mounts each one read-only and refuses any that provides
# or obscures one of the four QML targets, one of the Hero icon targets, the slot
# or the preserved copy.
layer_inventory() {
  inventory=
  for other in "$IMGDIR"/overlay*.img; do
    exists "$other" && [ "$other" != "$IMG" ] || continue
    case "${other##*/}" in *[!a-zA-Z0-9_.-]*) return 1 ;; esac
    other_sha=$(sha "$other") || return 1
    if [ "$1" = inspect ]; then
      # Every boot candidate, including ones not mounted now.
      mount_image "$other" -b -r -t qnx6 "$other" "$SCRATCH/mnt" || return 1
      for rel in $HMI_FILES "${SLOT#"$MP/"}" "${PRESERVED#"$MP/"}"; do
        if ! path_unshadowed "$SCRATCH/mnt" "$rel"; then
          say "overlay conflict: ${other##*/} provides or obscures $rel"
          SHADOWED=${other##*/}
          return 1
        fi
      done
      unmount_image && [ "$(sha "$other")" = "$other_sha" ] || return 1
    fi
    inventory=${inventory:+$inventory
}"$other_sha $other"
  done
}

stop_loopback() {
  [ "$loop_starting" = 0 ] || return 1
  [ -n "$loop_pid" ] || return 0
  kill "$loop_pid" 2>/dev/null || true
  tries=0
  while exists "$DEV" && [ "$tries" -lt 10 ]; do sleep 1; tries=$((tries + 1)); done
  ! exists "$DEV" || return 1
  loop_pid=
}

# Copy the patched files into their same relative paths and build a qnx6 image.
# hmi_build STAGE OUT: 0 built and read back (digest in build_sha), 1 failed.
hmi_build() {
  stage=$1
  out=$2
  ! exists "$DEV" || { say "HMI: loopback device already exists"; return 1; }
  ( umask 022; set -C; : > "$out" ) 2>> "$LOG" || { say "HMI: cannot create $out"; return 1; }
  build_owned=1
  run_logged dinit dinit -hq -S4m "$out" >> "$LOG" 2>&1 || { say "HMI: dinit failed"; return 1; }
  say "HMI: dinit ok"
  [ -s "$out" ] || { say "HMI: the backing file is empty"; return 1; }
  loop_starting=1
  devb-loopback blk cache=512k,auto=none loopback fd="$out",prefix=yafchmi >> "$LOG" 2>&1 &
  loop_pid=$!
  loop_starting=0
  i=0
  while [ ! -e "$DEV" ] && [ "$i" -lt 10 ]; do sleep 1; i=$((i + 1)); done
  [ -e "$DEV" ] || { say "HMI: the loopback device never appeared"; return 1; }
  say "HMI: loopback device ready"
  run_logged mkqnx6fs mkqnx6fs -q -b 4096 "$DEV" >> "$LOG" 2>&1 || { say "HMI: mkqnx6fs failed"; return 1; }
  say "HMI: mkqnx6fs ok"
  mount_image "$DEV" -t qnx6 "$DEV" "$SCRATCH/mnt" ||
    { say "HMI: mount rw failed"; return 1; }
  for rel in $HMI_FILES; do
    mkdir -p "$SCRATCH/mnt/$(dirname "$rel")" 2>> "$LOG" || { say "HMI: mkdir in the image failed"; return 1; }
    cp "$stage/$rel" "$SCRATCH/mnt/$rel" 2>> "$LOG" || { say "HMI: copy into the image failed"; return 1; }
  done
  unmount_image || { say "HMI: umount after the copy failed"; return 1; }
  stop_loopback || { say "HMI: the loopback still holds $DEV"; return 1; }
  run_logged chkqnx6fs chkqnx6fs "$out" >> "$LOG" 2>&1 || { say "HMI: chkqnx6fs failed - image not published"; return 1; }
  say "HMI: chkqnx6fs ok"
  build_sha=$(sha "$out") || { say "HMI: cannot hash the built image"; return 1; }
  mount_image "$out" -b -r -t qnx6 "$out" "$SCRATCH/mnt" ||
    { say "HMI: read-back mount from $IMGDIR failed"; return 1; }
  for rel in $HMI_FILES; do
    a=$(sha "$stage/$rel") && b=$(sha "$SCRATCH/mnt/$rel") &&
      [ "$a" = "$b" ] || { say "HMI: read-back differs for $rel"; return 1; }
  done
  unmount_image || { say "HMI: umount after read-back failed"; return 1; }
  [ "$(sha "$out")" = "$build_sha" ] || { say "HMI: image bytes changed during read-back"; return 1; }
  say "HMI: read-back matches (SHA-256) for every HMI file"
}

do_hmi() {
  RC=9
  for fragment in $FRAGMENTS; do
    plain "$FRAGDIR/$fragment.fragment" && [ -s "$FRAGDIR/$fragment.fragment" ] ||
      { FAILMSG="missing required HMI fragment $fragment"; return 1; }
  done
  set -- $FRAGMENTS
  expected_fragments=$#
  set -- "$FRAGDIR"/*.fragment
  [ "$#" -eq "$expected_fragments" ] ||
    { FAILMSG="unexpected extra HMI fragments"; return 1; }

  RC=10
  mkdir "$SCRATCH/stage" 2>> "$LOG" ||
    { FAILMSG="cannot create the HMI staging tree"; return 1; }
  for rel in $HMI_QML_FILES; do
    src=$MP/$rel
    plain "$src" || { RC=8; FAILMSG="missing or non-regular stock file $src"; return 1; }
    mkdir -p "$SCRATCH/stage/$(dirname "$rel")" 2>> "$LOG" &&
      cp "$src" "$SCRATCH/stage/$rel" 2>> "$LOG" ||
      { FAILMSG="cannot stage stock file $src"; return 1; }
    say "HMI: staged $rel"
  done

  RC=9
  sh "$USB/tools/apply-hmi-fragments.sh" "$SCRATCH/stage" "$FRAGDIR" >> "$LOG" 2>&1 ||
    { FAILMSG="the HMI applier refused the fragment set"; return 1; }
  for rel in $ICON_FILES; do
    src=$ICONDIR/$rel
    expected=$(payload_digest "$src" "hmi/icons/$rel") ||
      { FAILMSG="missing or unverified HMI icon $rel"; return 1; }
    dst=$SCRATCH/stage/$ICON_ROOT/$rel
    mkdir -p "$SCRATCH/stage/$ICON_ROOT/$(dirname "$rel")" 2>> "$LOG" &&
      cp "$src" "$dst" 2>> "$LOG" &&
      [ "$(sha "$dst")" = "$expected" ] ||
      { FAILMSG="cannot stage HMI icon $rel"; return 1; }
    say "HMI: staged icon $rel"
  done
  for rel in $HMI_QML_FILES; do
    hmi_balanced "$SCRATCH/stage/$rel" ||
      { FAILMSG="unbalanced braces or brackets in $rel"; return 1; }
  done

  RC=10
  hmi_build "$SCRATCH/stage" "$BUILD" ||
    { FAILMSG="the HMI image build or read-back failed"; return 1; }
  RC=0
  if [ "$MODE" = rehearse ]; then
    say "HMI rehearsed: read-back verified; would publish $IMG; no boot image published"
  fi
}

# An owner record is a constrained tuple of authenticated byte digests, not a
# declaration that an arbitrary pre-existing Old file belongs to us. The optional
# sixth field is the exact factory bytes preserved from a recovered legacy Old:
#   YAFC1 <stock> <slot> <preserved or -> <image or -> [<legacy Old2 or ->]
state_record() {
  plain "$1" && awk -v stock="$FACTORY" '
    function hash(s) { return length(s) == 64 && s ~ /^[0-9a-f]+$/ }
    NR != 1 || (NF != 5 && NF != 6) || $1 != "YAFC1" || $2 != stock || !hash($3) ||
      (NF == 6 && $6 != "-" && $6 != stock) ||
      $0 != $1 " " $2 " " $3 " " $4 " " $5 (NF == 6 ? " " $6 : "") { exit 1 }
    $4 == "-" { if ($3 != stock || $5 != "-" || (NF == 6 && $6 != "-" && $6 != stock)) exit 1; print; next }
    $3 == stock && $4 == stock && NF == 6 && $6 == stock { print; next }
    $4 != stock || $3 == stock || ($5 != "-" && !hash($5)) { exit 1 }
    { print }
    END { if (NR != 1) exit 1 }
  ' "$1"
}
read_pair() {
  directory "$MP/apps" && directory "$MP/apps/usr" && directory "$LIB" &&
    have_slot=$(sha "$SLOT") && have_old=$(fingerprint "$PRESERVED") &&
    have_old2=$(fingerprint "$LEGACY") &&
    have_image=$(fingerprint "$IMG") && have_owner=$(fingerprint "$OWNER")
}
seal() {
  for part in before owner.before mounts logo layers scripts slot; do sha "$1/$part" || return 1; done
  for part in old old2 image; do
    if exists "$1/$part"; then sha "$1/$part" || return 1; fi
  done
}
unchanged_pair() {
  read_pair &&
    [ "$have_slot $have_old $have_old2 $have_image $have_owner" = "$before_slot $before_old $before_old2 $before_image $before_owner" ]
}
legacy_seal() {
  for part in intent mounts logo layers scripts; do sha "$1/$part" || return 1; done
}
write_legacy_intent() {
  ( umask 077; mkdir "$LEGACY_INTENT" ) || return 1
  printf 'YAFC1 %s %s\n' "$FACTORY" "$before_slot" > "$LEGACY_INTENT/intent" &&
    printf '%s\n' "$MOUNTS0" > "$LEGACY_INTENT/mounts" &&
    printf '%s\n' "$LOGO0" > "$LEGACY_INTENT/logo" &&
    printf '%s\n' "$LAYERS" > "$LEGACY_INTENT/layers" &&
    printf '%s\n' "$SUMS0" > "$LEGACY_INTENT/scripts" &&
    legacy_seal "$LEGACY_INTENT" > "$LEGACY_INTENT/seal" && sync3
}
remove_legacy_intent() {
  rm -rf "$LEGACY_INTENT" 2>> "$LOG" || return 1
  sync3
}

# Persist the exact previous files, mount order, other-layer digests and script
# checksums, then publish the whole set with one rename. Nothing is written to
# the slot, the preserved copy, the image or the owner record before this.
snapshot() {
  prepare=$DATA/.installer-plan.$REQUEST
  ( umask 077; mkdir "$prepare" ) || return 1
  if printf '%s\n' "$before_record" > "$prepare/before" &&
     printf '%s\n' "$before_owner" > "$prepare/owner.before" &&
     printf '%s\n' "$MOUNTS0" > "$prepare/mounts" &&
     printf '%s\n' "$LOGO0" > "$prepare/logo" &&
     printf '%s\n' "$LAYERS" > "$prepare/layers" &&
     printf '%s\n' "$SUMS0" > "$prepare/scripts" &&
     cp "$SLOT" "$prepare/slot" && [ "$(sha "$prepare/slot")" = "$before_slot" ] &&
     { [ "$before_old" = - ] ||
       { cp "$PRESERVED" "$prepare/old" && [ "$(sha "$prepare/old")" = "$before_old" ]; }; } &&
     { [ "$before_old2" = - ] ||
       { cp "$LEGACY" "$prepare/old2" && [ "$(sha "$prepare/old2")" = "$before_old2" ]; }; } &&
     { [ "$before_image" = - ] ||
       { cp "$IMG" "$prepare/image" && [ "$(sha "$prepare/image")" = "$before_image" ]; }; } &&
     seal "$prepare" > "$prepare/seal" && sync3 && unchanged_pair &&
     verify_layers && base_only && ! exists "$JOURNAL"; then
    mv "$prepare" "$JOURNAL" || return 1
    journal_owned=1
    sync3
  else
    rm -rf "$prepare" 2>> "$LOG" || true
    return 1
  fi
}

load_journal() {
  directory "$JOURNAL" && plain "$JOURNAL/seal" &&
    journal_seal=$(seal "$JOURNAL") && [ "$journal_seal" = "$(cat "$JOURNAL/seal")" ] &&
    before_record=$(state_record "$JOURNAL/before") || return 1
  set -- $before_record
  before_slot=$3 before_old=$4 before_image=$5 before_old2=${6:--}
  [ "$(fingerprint "$JOURNAL/old2")" = "$before_old2" ] || return 1
  before_owner=$(cat "$JOURNAL/owner.before") &&
    { [ "$before_owner" = - ] || [ "$before_owner" = "$(sha "$JOURNAL/before")" ]; } &&
    [ "$(sha "$JOURNAL/slot")" = "$before_slot" ] &&
    [ "$(fingerprint "$JOURNAL/old")" = "$before_old" ] &&
    [ "$(fingerprint "$JOURNAL/image")" = "$before_image" ] || return 1
  # An absent owner record is only valid for the clean stock slot or the exact
  # authenticated legacy pair.
  [ "$before_owner" != - ] ||
    [ "$before_slot $before_old $before_image" = "$FACTORY - -" ] ||
    [ "$before_slot $before_old $before_old2 $before_image" = "$FACTORY $FACTORY $FACTORY -" ] || return 1
  MOUNTS0=$(cat "$JOURNAL/mounts") && validate_stack "$MOUNTS0" &&
    LOGO0=$(cat "$JOURNAL/logo") && { [ "$LOGO0" = 0 ] || [ "$LOGO0" = 1 ]; } &&
    LAYERS=$(cat "$JOURNAL/layers") && SUMS0=$(cat "$JOURNAL/scripts") && [ -n "$SUMS0" ] || return 1
  next_slot=$before_slot next_old=$before_old next_image=$before_image next_owner=$before_owner
  next_old2=$before_old2
  if exists "$JOURNAL/after"; then
    after_record=$(state_record "$JOURNAL/after") || return 1
    set -- $after_record
    next_slot=$3 next_old=$4 next_image=$5 next_owner=$(sha "$JOURNAL/after") || return 1
    next_old2=${6:--}
  fi
  legacy_rollback=0
  recover_old2=$next_old2
  if [ "$before_old2" != - ] && [ "$before_old" = - ] &&
     [ "$next_old" = "$FACTORY" ] && [ "$next_old2" = "$before_old2" ]; then
    legacy_rollback=1
    recover_old2=-
  fi
}

prepare_change() {  # prepare_change SLOT OLD IMAGE OLD2: record the intended state first
  if [ "$4" = - ] && [ "$before_old2" = - ]; then
    record="YAFC1 $FACTORY $1 $2 $3"
  else
    record="YAFC1 $FACTORY $1 $2 $3 $4"
  fi
  ( umask 077; set -C; printf '%s\n' "$record" > "$JOURNAL/after.new" ) &&
    state_record "$JOURNAL/after.new" >/dev/null && sync3 &&
    mv "$JOURNAL/after.new" "$JOURNAL/after" && sync3 && load_journal
}

verify_layers() {
  layer_inventory hashes && [ "$inventory" = "$LAYERS" ]
}

known_pair() {
  read_pair &&
    either "$have_slot" "$before_slot" "$next_slot" &&
    either "$have_old" "$before_old" "$next_old" &&
    either "$have_old2" "$before_old2" "$next_old2" &&
    either "$have_image" "$before_image" "$next_image" &&
    either "$have_owner" "$before_owner" "$next_owner"
}

change_file() {  # change_file DEST BEFORE PLANNED DESIRED SOURCE TEMP MODE
  previous=$(fingerprint "$1") && either "$previous" "$2" "$3" || return 1
  [ "$previous" != "$4" ] || return 0
  if [ "$4" = - ]; then
    rm "$1" && sync3 && ! exists "$1"
  else
    put_verified "$5" "$4" "$1" "$6" "$7"
  fi
}

# Put back the journaled previous state. Every file must be either its recorded
# previous or planned bytes; anything else is unknown and is left alone.
rollback() {
  load_journal && verify_layers && known_pair || return 1
  recovery_stack=$(mp_lines) && validate_stack "$recovery_stack" || return 1
  if [ "$recovery_stack" = "$MOUNTS0" ] && unchanged_pair && [ "$base_dirty" = 0 ] &&
     [ "$legacy_rollback" = 0 ]; then
    logo_restore && check_scripts "$SUMS0"
    return
  fi
  reduce_mounts "$recovery_stack" && known_pair || return 1
  if [ "$legacy_rollback" = 1 ] || [ "$have_slot $have_old" != "$before_slot $before_old" ]; then
    # The slot never points at YAFC without the stock copy beside it.
    base_write || return 1
    if [ "$before_old" != - ]; then
      change_file "$PRESERVED" "$before_old" "$next_old" "$before_old" "$JOURNAL/old" "$TMP" 755 || return 1
    fi
    change_file "$SLOT" "$before_slot" "$next_slot" "$before_slot" "$JOURNAL/slot" "$TMP" 755 || return 1
    if [ "$before_old" = - ] && [ "$legacy_rollback" = 1 ]; then
      change_file "$PRESERVED" "$before_old" "$next_old" "$FACTORY" "$JOURNAL/slot" "$TMP" 755 || return 1
    fi
  fi
  if [ "$before_old" = - ] && [ "$legacy_rollback" = 0 ]; then
    change_file "$PRESERVED" "$before_old" "$next_old" - "" "$TMP" 755 || return 1
  fi
  change_file "$LEGACY" "$before_old2" "$recover_old2" "$before_old2" "$JOURNAL/old2" "$TMP" 644 &&
    [ "$before_old2" = "$recover_old2" ] || [ "$before_old2" = - ] ||
      say "legacy-restore: restored $LEGACY sha256=$before_old2" || return 1
  change_file "$IMG" "$before_image" "$next_image" "$before_image" "$JOURNAL/image" "$RESTORE_IMG" 644 &&
    change_file "$OWNER" "$before_owner" "$next_owner" "$before_owner" "$JOURNAL/before" "$OWNER_TMP" 600 &&
    restore_base && verify_layers && replay_mounts "$MOUNTS0" &&
    { [ "$legacy_rollback" = 1 ] &&
        [ "$have_slot $have_old $have_old2 $have_image $have_owner" = "$before_slot $FACTORY - $before_image $before_owner" ] ||
      [ "$legacy_rollback" = 0 ] && unchanged_pair; } &&
    [ "$(mp_lines)" = "$MOUNTS0" ] && check_scripts "$SUMS0"
}
find_legacy_intent() {
  exists "$LEGACY_INTENT" && return 0
  set -- "$DATA"/.installer-legacy.*
  [ $# -eq 1 ] && directory "$1" && plain "$1/seal" || return 1
  LEGACY_INTENT=$1
}

recover_legacy() {
  directory "$LEGACY_INTENT" && plain "$LEGACY_INTENT/seal" &&
    legacy_intent_seal=$(legacy_seal "$LEGACY_INTENT") &&
    [ "$legacy_intent_seal" = "$(cat "$LEGACY_INTENT/seal")" ] &&
    intent_record=$(cat "$LEGACY_INTENT/intent") &&
    set -- $intent_record &&
    [ $# -eq 3 ] && [ "$1" = YAFC1 ] && [ "$2" = "$FACTORY" ] &&
    legacy_sha=$2 && [ "$3" = "$FACTORY" ] &&
    MOUNTS0=$(cat "$LEGACY_INTENT/mounts") && validate_stack "$MOUNTS0" &&
    LOGO0=$(cat "$LEGACY_INTENT/logo") && { [ "$LOGO0" = 0 ] || [ "$LOGO0" = 1 ]; } &&
    LAYERS=$(cat "$LEGACY_INTENT/layers") && SUMS0=$(cat "$LEGACY_INTENT/scripts") &&
    [ -n "$SUMS0" ] || return 1
  read_pair || return 1
  [ "$have_image" = - ] && [ "$have_owner" = - ] || return 1
  recovery_stack=$(mp_lines) && validate_stack "$recovery_stack" &&
    reduce_mounts "$recovery_stack" || return 1
  if [ "$have_slot" = "$FACTORY" ] && [ "$have_old" = "$legacy_sha" ] && [ "$have_old2" = - ]; then
    :
  elif [ "$have_slot" = "$FACTORY" ] && [ "$have_old" = - ] && [ "$have_old2" = "$legacy_sha" ]; then
    base_write || return 1
    run_logged legacy-restore mv "$LEGACY" "$PRESERVED" 2>> "$LOG" && sync3 &&
      [ "$(sha "$PRESERVED")" = "$legacy_sha" ] && ! exists "$LEGACY" || return 1
  elif [ "$have_slot" = "$FACTORY" ] && [ "$have_old" = "$legacy_sha" ] && [ "$have_old2" = "$legacy_sha" ]; then
    base_write || return 1
    rm "$PRESERVED" && sync3 &&
      run_logged legacy-restore mv "$LEGACY" "$PRESERVED" 2>> "$LOG" && sync3 &&
      [ "$(sha "$PRESERVED")" = "$legacy_sha" ] && ! exists "$LEGACY" || return 1
  elif [ "$have_slot" = - ] && [ "$have_old" = - ] && [ "$have_old2" = "$legacy_sha" ]; then
    base_write || return 1
    run_logged legacy-restore mv "$LEGACY" "$SLOT" 2>> "$LOG" && sync3 &&
      [ "$(sha "$SLOT")" = "$legacy_sha" ] && ! exists "$LEGACY" || return 1
  else
    return 1
  fi
  restore_base && verify_layers && replay_mounts "$MOUNTS0" &&
    [ "$(mp_lines)" = "$MOUNTS0" ] && check_scripts "$SUMS0" &&
    remove_legacy_intent &&
    say "legacy-restore: restored $SLOT sha256=$legacy_sha; Old2 absent" || return 1
}

settle_journal() {
  # A single same-filesystem rename is the commit point. Do not erase the only
  # rollback evidence until that rename has been synced.
  settled=$DATA/.installer-settled.$REQUEST
  ! exists "$settled" && mv "$JOURNAL" "$settled" || return 1
  journal_owned=0
  legacy_committed=1
  remove_legacy_intent || true
  if ! sync3; then
    FAILMSG="transaction rename completed but commit durability is unknown; inspect $settled"
    return 1
  fi
  for part in before owner.before mounts logo layers scripts seal slot old old2 image after after.new; do
    if exists "$settled/$part"; then
      plain "$settled/$part" && rm "$settled/$part" ||
        { say "warning: settled journal retained at $settled"; return 0; }
    fi
  done
  rmdir "$settled" 2>> "$LOG" || say "warning: settled journal retained at $settled"
}

abort() { FAILMSG=$1; RC=${2:-4}; exit "$RC"; }
cleanup_failed() {
  FAILMSG="${FAILMSG:+$FAILMSG; }$1"
  [ "$RC" -ne 0 ] || RC=$2
}
finish() {
  status=$?
  trap - EXIT
  trap '' HUP INT TERM
  [ "$status" -eq 0 ] || [ -n "$FAILMSG" ] || cleanup_failed "installer stopped unexpectedly (exit $status)" 4
  failed_phase=$PHASE
  PHASE=cleanup
  say "cleanup: entered after stage=$failed_phase exit=$status journal_owned=$journal_owned" || true
  if [ "$journal_owned" = 1 ]; then
    if rollback; then
      say "rollback: previous state and mount order verified" || true
      if settle_journal; then
        cleanup_failed "rolled back after stage $failed_phase: the previous library bytes are back in the slot; previous backup, image, ownership and mount order verified" 4
      else
        cleanup_failed "previous state verified but the journal could not be finalized; do not retry" 4
      fi
    else
      say "rollback: not verified; journal retained" || true
      # Put the recorded layer order back if that is exact; never force it.
      [ -z "$MOUNTS0" ] || restore_stack "$MOUNTS0" || true
      observed=$(mp_lines) || observed=unreadable
      cleanup_failed "cannot verify restoration after stage $failed_phase; journal retained at $JOURNAL for RUN-YAFC-RECOVER after a restart or manual recovery; expected mounts [$MOUNTS0]; observed mounts [$observed]" 5
    fi
  fi
  if [ "$journal_owned" != 1 ] && [ -n "$MOUNTS0" ]; then
    restore_stack "$MOUNTS0" || cleanup_failed "cannot restore original mount order" 5
  fi
  if [ "$legacy_committed" = 0 ] && [ "$journal_owned" != 1 ] && find_legacy_intent; then
    if [ "$failed_phase" != recovery ] && recover_legacy; then
      cleanup_failed "rolled back after stage $failed_phase: the legacy duplicate is back in the slot as the preserved copy and Old2 was removed; no other change" 4
    else
      restore_base || true
      cleanup_failed "legacy rename restoration not verified; intent retained" 4
    fi
  fi
  if unmount_image && stop_loopback; then
    if [ "$scratch_owned" = 1 ]; then
      scratch_mounts=$(mounts_at "$SCRATCH") && [ -z "$scratch_mounts" ] &&
        rm -rf "$SCRATCH" 2>> "$LOG" || cleanup_failed "cannot remove owned scratch safely; scratch retained" 10
    fi
    if [ "$build_owned" = 1 ] && exists "$BUILD"; then
      plain "$BUILD" && rm "$BUILD" || cleanup_failed "cannot remove owned inert image backing $BUILD" 10
    fi
  else
    cleanup_failed "cannot release the HMI mount or loopback; scratch retained and $BUILD kept" 10
  fi
  if [ "$config_tmp_owned" = 1 ]; then
    rm -f "$CONFIG_TMP" 2>> "$LOG" || cleanup_failed "cannot remove owned config temporary file" 4
  fi
  rmdir "$LOCK" 2>> "$LOG" || cleanup_failed "cannot release installer lock" 4
  PHASE=$failed_phase
  [ -z "$FAILMSG" ] || die "$FAILMSG" "$RC"
  ok
}

# --- preflight ---------------------------------------------------------------------
PHASE=preflight
say "preflight: started" || true
if [ "$MODE" = install ]; then
  new_sha=$(payload_digest "$NEW") && [ "$new_sha" != "$FACTORY" ] ||
    die "missing or invalid slot payload" 3
  probe_sha=$(payload_digest "$PROBE") || die "missing or invalid loader probe" 3
  say "preflight: payload and probe digests verified" || true
fi
mkdir -p "$DATA" && directory "$DATA" && directory "$IMGDIR" || die "invalid storage directory" 3
( umask 077; mkdir "$LOCK" ) 2>> "$LOG" ||
  die "installer lock exists or is inaccessible; a restart clears a stale lock" 3
trap finish EXIT
trap 'abort "installer interrupted at $PHASE" 5' HUP INT TERM
screen_start || :
detect_base
say "preflight: storage and lock verified; base=${BASEDEV:-not found}" || true

# --- recover: journaled previous state, authenticated, or nothing -----------------
if [ "$MODE" = recover ]; then
  PHASE=recovery
  say "recovery: authenticating journal and restoring previous state" || true
  if exists "$JOURNAL"; then
    journal_owned=1
    rollback || abort "recovery refused: unauthenticated journal, unknown file state, busy layer or write/read-back failure" 5
    say "previous slot, backup, image, ownership and mount order verified"
    settle_journal || abort "${FAILMSG:-cannot finalize recovery}"
  elif find_legacy_intent; then
    recover_legacy || abort "legacy rename recovery refused: unauthenticated intent or unknown file state" 5
  else
    abort "no pending installer transaction to recover" 3
  fi
  exit 0
fi

! exists "$JOURNAL" ||
  abort "pending transaction from an interrupted request; preserve the logs and use RUN-YAFC-RECOVER" 3
! find_legacy_intent ||
  abort "pending legacy rename intent; use RUN-YAFC-RECOVER" 3
stack0=$(mp_lines) && validate_stack "$stack0" || {
  say "mount table at refusal (base device: ${BASEDEV:-not found}):"
  mount 2>/dev/null | awk -v root="$MP" '$2 == "on" && ($3 == root || index($3, root "/") == 1) &&
    $0 ~ /^[A-Za-z0-9_./()=, +:-]+$/ { print }' |
    while IFS= read -r row; do say "mount: $row" || true; done
  abort "unexpected mount stack: expected one hd partition and read-only boot images at $MP, with only the station logo image allowed below it; the /fs/mp mount table is in install.log" 3
}
MOUNTS0=$stack0
say "preflight: mount stack verified" || true
logo_now=$(logo_line) || abort "unexpected mount stack: cannot read the mount table" 3
[ -z "$logo_now" ] || LOGO0=1
read_pair || abort "active slot, stock backup, legacy backup, image or ownership record is not a plain readable file" 3
before_slot=$have_slot before_old=$have_old before_old2=$have_old2 before_image=$have_image before_owner=$have_owner
say "preflight: slot=$before_slot preserved=$before_old image=$before_image owner=$before_owner" || true
before_record="YAFC1 $FACTORY $before_slot $before_old $before_image"
if [ "$before_owner" = - ]; then
  [ "$before_slot" = "$FACTORY" ] ||
    abort "unknown stock slot: observed SHA-256 $before_slot; nothing changed" 3
  before_record="$before_record $before_old2"
  if [ "$MODE" = install ] && [ "$before_old" = "$FACTORY" ]; then
    [ "$before_image" = - ] ||
      abort "unowned HMI image with legacy stock backup; nothing changed" 3
    [ "$before_old2" = - ] ||
      abort "legacy Old2 already exists; nothing changed" 3
  else
    [ "$before_old $before_image" = "- -" ] ||
      abort "unowned preserved library or HMI image; nothing changed" 3
    [ "$before_old2" = - ] || abort "unowned legacy Old2; nothing changed" 3
  fi
else
  owner_record=$(state_record "$OWNER") || abort "ownership record is malformed; nothing changed" 3
  set -- $owner_record
  [ "$3 $4 $5" = "$before_slot $before_old $before_image" ] && [ "${6:--}" = "$before_old2" ] ||
    abort "ownership record does not match the active slot, stock backup and HMI image; nothing changed" 3
  before_record=$owner_record
fi
say "preflight: ownership verified" || true
if { [ "$MODE" = remove ] && [ "$before_old" = - ]; } ||
   { [ "$MODE" = remove-hmi ] && [ "$before_image" = - ]; }; then
  say "nothing owned to remove; verified current state"
  exit 0
fi
SUMS0=$(sums) || abort "cannot read recovery script checksums on the original stack" 3
( umask 077; mkdir "$SCRATCH" ) || abort "scratch exists or is inaccessible; left unchanged" 10
scratch_owned=1
mkdir "$SCRATCH/mnt" || abort "cannot create image inspection mountpoint" 10

PHASE=overlay-check
screen_progress 20 "Inspecting boot overlays."
layer_inventory hashes || abort "cannot inventory boot overlays; nothing changed" 3
LAYERS=$inventory
printf '%s\n' "$LAYERS" | while IFS= read -r row; do
  [ -z "$row" ] || say "overlay inventory verified: $row" || true
done
for mounted in $(names "$MOUNTS0"); do
  [ "$mounted" != "$BASEDEV" ] || continue
  if [ "$mounted" = "$IMG" ]; then
    [ "$before_image" != - ] || abort "mounted YAFC backing image missing" 3
  else
    printf '%s\n' "$LAYERS" | awk -v path="$mounted" '$2 == path { seen=1 } END { exit !seen }' ||
      abort "mounted overlay backing image absent from inspected boot set" 3
  fi
done
if [ "$MODE" = install ]; then
  stage_probe || abort "cannot stage and verify loader probe in RAM" 3
fi

# --- mount reduction and build: still no slot, backup or image write -------------
PHASE=mount-reduction
screen_progress 30 "Preparing the mount stack."
reduce_mounts "$MOUNTS0" || abort "$MOUNT_ERROR; no files written" 5
unchanged_pair || abort "pair changed when exposing the base; no files written" 3

# Nothing is mounted now, so every boot candidate can be mounted read-only once to
# prove it does not shadow a YAFC target. Mounting a candidate that is already
# mounted fails with EBUSY on the radio, so this runs after the reduction, not
# before it.
PHASE=overlay-inspect
screen_progress 40 "Checking for overlay conflicts."
SHADOWED=
if ! layer_inventory inspect; then
  [ -z "$SHADOWED" ] || abort "boot overlay $SHADOWED shadows a YAFC target path; no files written" 3
  abort "cannot prove boot overlays do not shadow YAFC target paths; no files written" 3
fi
[ "$inventory" = "$LAYERS" ] || abort "boot overlay set changed during inspection; no files written" 3
MOUNTS_FINAL=$MOUNTS0
SUMS_FINAL=$SUMS0
if [ "$MODE" = remove ] || [ "$MODE" = remove-hmi ]; then
  MOUNTS_FINAL=$(without_own_image "$MOUNTS0")
  if [ "$MOUNTS_FINAL" != "$MOUNTS0" ]; then
    # Compare before and after against exactly the same post-removal layering.
    replay_mounts "$MOUNTS_FINAL" && [ "$(mp_lines)" = "$MOUNTS_FINAL" ] && SUMS_FINAL=$(sums) ||
      abort "cannot baseline recovery scripts on the post-removal mount stack; no files written" 5
    reduce_mounts "$MOUNTS_FINAL" || abort "$MOUNT_ERROR; no files written" 5
  fi
fi
if [ "$MODE" = install ] || [ "$MODE" = rehearse ]; then
  PHASE=hmi-build
  screen_progress 50 "Building and verifying the HMI image."
  do_hmi || exit "$RC"
fi
if [ "$MODE" = install ]; then
  PHASE=config
  seed_config || abort "cannot initialize camera.conf; no slot or image writes"
fi

# --- transaction ---------------------------------------------------------------------
PHASE=journal
screen_progress 60 "Saving the previous state."
if [ "$MODE" = install ] && [ "$before_owner" = - ] && [ "$before_old" = "$FACTORY" ]; then
  write_legacy_intent || abort "cannot persist authenticated legacy rename intent"
  base_write || abort "mount -uw failed before legacy rename"
  legacy_sha=$before_old
  run_logged legacy-rename mv "$PRESERVED" "$LEGACY" 2>> "$LOG" && sync3 &&
    ! exists "$PRESERVED" && [ "$(sha "$LEGACY")" = "$legacy_sha" ] ||
    abort "legacy rename failed; original Old or exact Old2 required for recovery"
  say "legacy-rename: $PRESERVED -> $LEGACY sha256=$legacy_sha" || true
  put_verified "$SLOT" "$legacy_sha" "$PRESERVED" "$TMP" 755 ||
    abort "legacy backup failed; original Old or exact Old2 required for recovery"
  before_old=$legacy_sha before_old2=$legacy_sha
  before_record="YAFC1 $FACTORY $before_slot $before_old $before_image $before_old2"
  say "legacy-backup: $PRESERVED sha256=$legacy_sha" || true
fi
say "journal: saving previous state" || true
snapshot || abort "cannot persist exact previous files and mount order; no slot or image writes"
load_journal || abort "cannot verify the saved previous files"
say "journal: previous state authenticated" || true
remove_legacy_intent || say "warning: authenticated legacy intent retained beside journal" || true
case "$MODE" in
  install)
    prepare_change "$new_sha" "$FACTORY" "$build_sha" "$next_old2" ||
      abort "cannot persist the intended slot and image digests"
    PHASE=slot-write
    screen_progress 70 "Installing and verifying the camera library."
    base_write || abort "mount -uw failed"
    old_source=$JOURNAL/old
    [ "$before_old" != - ] || old_source=$JOURNAL/slot
    change_file "$PRESERVED" "$before_old" "$next_old" "$next_old" "$old_source" "$TMP" 755 &&
      change_file "$SLOT" "$before_slot" "$next_slot" "$next_slot" "$NEW" "$TMP" 755 ||
      abort "cannot write or verify the new slot and preserved stock library"
    say "slot and preserved library: write and SHA-256 read-back verified" || true
    PHASE=loader-probe
    probe_installed || abort "the installed pair failed the loader probe: $PROBE_ERROR"
    say "the installed pair passed the loader probe"
    PHASE=base-readonly
    restore_base || abort "cannot restore original base access (mount -ur failed)"
    PHASE=image-publish
    [ "$(fingerprint "$IMG")" = "$before_image" ] && [ "$(sha "$BUILD")" = "$next_image" ] &&
      sync3 && mv -f "$BUILD" "$IMG" && sync3 && [ "$(sha "$IMG")" = "$next_image" ] ||
      abort "cannot publish or read back the HMI image" 12
    say "HMI: published $IMG"
    ;;
  rehearse)
    PHASE=slot-rehearse
    base_write && put_verified "$JOURNAL/slot" "$before_slot" "$SLOT" "$TMP" 755 ||
      abort "rehearsal slot write failed"
    say "rehearsal: wrote the exact current slot bytes"
    PHASE=base-readonly
    restore_base || abort "cannot restore original base access (mount -ur failed)"
    ;;
  remove)
    prepare_change "$FACTORY" - - - || abort "cannot persist the intended stock state"
    PHASE=slot-remove
    screen_progress 70 "Restoring the camera library."
    base_write && change_file "$SLOT" "$before_slot" "$next_slot" "$next_slot" "$JOURNAL/old" "$TMP" 755 &&
      change_file "$PRESERVED" "$before_old" "$next_old" - "" "$TMP" 755 ||
      abort "cannot restore the authenticated stock slot or remove the owned backup"
    say "removed YAFC: the unit's own library is back in the slot"
    PHASE=base-readonly
    restore_base || abort "cannot restore original base access (mount -ur failed)"
    PHASE=image-remove
    change_file "$IMG" "$before_image" "$next_image" - "" "$RESTORE_IMG" 644 ||
      abort "cannot delete the owned HMI image" 12
    ;;
  remove-hmi)
    prepare_change "$before_slot" "$before_old" - "$before_old2" || abort "cannot persist the intended HMI-only removal"
    PHASE=image-remove
    change_file "$IMG" "$before_image" "$next_image" - "" "$RESTORE_IMG" 644 ||
      abort "cannot delete the owned HMI image" 12
    ;;
esac
[ "$before_image" = "$next_image" ] || [ "$next_image" != - ] || say "removed $IMG"
PHASE=mount-replay
screen_progress 80 "Restoring the mount stack."
verify_layers && replay_mounts "$MOUNTS_FINAL" && [ "$(mp_lines)" = "$MOUNTS_FINAL" ] ||
  abort "cannot restore the exact intended mount order" 5
PHASE=recovery-script-check
# Same layer list as the baseline. The only possibly changed layer is the YAFC
# image, built and read back with the four QML files and the ten Hero icons,
# and nothing else.
check_scripts "$SUMS_FINAL" || abort "$SCRIPT_ERROR" 6
PHASE=commit
screen_progress 90 "Verifying and committing the transaction."
if [ "$MODE" != rehearse ]; then
  change_file "$OWNER" "$before_owner" "$next_owner" "$next_owner" "$JOURNAL/after" "$OWNER_TMP" 600 ||
    abort "cannot publish verified ownership"
fi
read_pair && [ "$have_slot $have_old $have_old2 $have_image $have_owner" = "$next_slot $next_old $next_old2 $next_image $next_owner" ] ||
  abort "commit read-back does not match the planned state"
say "commit: slot, preserved library, image and owner read-back verified" || true
settle_journal || abort "${FAILMSG:-cannot finalize installer transaction}"
say "committed and verified"
# The finish checks now compare against the committed layering.
MOUNTS0=$MOUNTS_FINAL
SUMS0=$SUMS_FINAL
