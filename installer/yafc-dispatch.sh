#!/bin/sh
# yafc-dispatch.sh: run the operation selected by the package descriptor.
# The USB hook invokes this on each insertion. An unfinished request is retained
# in yafc-install/request.running and blocks subsequent requests on this stick.
set -eu

case "$0" in
  */SyncMyMod/autoinstall.sh) USB=${0%/SyncMyMod/autoinstall.sh} ;;
  *) echo "install me as <USB>/SyncMyMod/autoinstall.sh" >&2; exit 1 ;;
esac
# Resolve to absolute: the installer's own path comparisons and the test harness
# match on full paths. The unit itself always calls us with an absolute $0, but
# a rehearsed or automated run may pass a relative one.
case "$USB" in
  /*) ;;
  *) USB=$(cd "$USB" && pwd) || { echo "cannot resolve USB root path" >&2; exit 1; } ;;
esac
PATH=${PATH:+$PATH:}/proc/boot:/bin:/usr/bin:/fs/mp/bin:/fs/mp/usr/bin:/fs/rwdata/dev
export PATH
WORK=$USB/yafc-install.sh
REPORT=$USB/yafc-install

seen() {
  mkdir -p "$REPORT" 2>/dev/null || true
  echo "$* $(date -u 2>/dev/null)" >> "$REPORT/seen.log" 2>/dev/null || true
}

# On-screen notice through utserviceutility popup, the same call the worker
# uses. Best effort and bounded: a missing or stuck utility must never change
# what the dispatcher does, so its status is ignored and it is killed after 5 s.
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

if [ ! -f "$WORK" ]; then
  echo "missing $WORK" >&2
  seen "refused: missing yafc-install.sh at the stick root"
  popup "YAFC refused: yafc-install.sh is missing from this stick. Nothing was changed. Copy the whole zip to the stick again."
  exit 1
fi

operation=$USB/yafc-operation
if [ ! -f "$operation" ] || [ -L "$operation" ]; then
  seen "refused: missing or invalid operation descriptor (yafc-operation)"
  popup "YAFC refused: the operation descriptor is missing or invalid. Nothing was changed. Details: yafc-install/seen.log."
  exit 1
fi
mode=$(cat "$operation") || exit 1
case "$mode" in
  install|remove|rehearse|remove-hmi|recover|disable) ;;
  *)
    seen "refused: invalid operation descriptor"
    popup "YAFC refused: invalid operation descriptor. Nothing was changed. Details: yafc-install/seen.log."
    exit 1 ;;
esac

state=$REPORT/request.running
if [ -e "$state" ] || [ -L "$state" ]; then
  seen "refused: an earlier request did not finish; preserve its state and receipts"
  popup "YAFC refused: an earlier request on this stick did not finish. Nothing was changed. Details: yafc-install/seen.log."
  exit 1
fi

stamp=$(date -u +%Y%m%dT%H%M%S 2>/dev/null) || stamp=
case "$stamp" in *[!0-9T]*) stamp= ;; esac
request=$stamp-$$
mkdir -p "$REPORT" && mkdir "$REPORT/request-$request" || exit 1
( umask 077; set -C; printf '%s\n' "$request" > "$state" ) && sync || exit 1
exec sh "$WORK" "$USB" "$mode" "$state"
