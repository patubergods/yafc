#!/bin/sh
# Assemble a YAFC stick: everything the installer needs, in the layout it expects.
#
#   sh tools/make-usb.sh /media/<you>/<STICK> MODE
#
# Build the library and loader probe first. MODE is install, remove, rehearse,
# remove-hmi, recover, or disable; the operation runs on insertion.
set -eu

if [ "$#" -ne 2 ]; then
  echo "Usage: $0 <dest> <install|remove|rehearse|remove-hmi|recover|disable>" >&2
  exit 1
fi
case "$2" in install|remove|rehearse|remove-hmi|recover|disable) ;; *) echo "Invalid operation: $2" >&2; exit 1 ;; esac

REPO=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
[ -f "$REPO/toolchain/bin/libyafc.so" ] ||
  { echo "Missing toolchain/bin/libyafc.so; run 'sh toolchain/build-slot.sh' first." >&2; exit 1; }
for endpoint in view session ready; do
  path=/fs/tmpfs/yafc-$endpoint
  LC_ALL=C grep -aFq "$path" "$REPO/toolchain/bin/libyafc.so" ||
    { echo "Slot library lacks the HMI mailbox protocol ($path); rebuild with 'sh toolchain/build-slot.sh'." >&2; exit 1; }
done
[ -f "$REPO/toolchain/probe/bin/slotprobe" ] ||
  { echo "Missing toolchain/probe/bin/slotprobe; run 'sh toolchain/probe/build-probe.sh' first." >&2; exit 1; }

DEST=$1
STICK=$DEST/SyncMyMod
if [ -e "$STICK" ] || [ -L "$STICK" ]; then
  if [ ! -d "$STICK" ] || [ -L "$STICK" ] || [ ! -f "$STICK/.yafc-usb" ] || [ -L "$STICK/.yafc-usb" ]; then
    echo "Refusing to use an unowned SyncMyMod directory: $STICK" >&2
    exit 1
  fi
else
  mkdir -p "$STICK"
  : > "$STICK/.yafc-usb"
fi

# Preserve evidence of an unfinished request.
if [ -e "$DEST/yafc-install/request.running" ] || [ -L "$DEST/yafc-install/request.running" ]; then
  echo "Refusing: $DEST/yafc-install/request.running exists. Preserve the request and logs." >&2
  exit 1
fi
if [ -L "$DEST/yafc-operation" ] || { [ -e "$DEST/yafc-operation" ] && [ ! -f "$DEST/yafc-operation" ]; }; then
  echo "Refusing invalid operation descriptor: $DEST/yafc-operation" >&2
  exit 1
fi

# Refresh, do not skip: the stamp proves this directory is ours, so the stick must
# match the repository. A skipped copy leaves a stale script, fragment or icon
# behind, and a stale fragment makes the applier refuse.
mkdir -p "$STICK" "$DEST/yafc-payload/hmi" "$DEST/tools"
cp -f "$REPO/installer/yafc-dispatch.sh" "$STICK/autoinstall.sh"
cp -f "$REPO/installer/yafc-install.sh" "$DEST/yafc-install.sh"
printf '%s\n' "$2" > "$DEST/yafc-operation"
cp -f "$REPO/tools/apply-hmi-fragments.sh" "$DEST/tools/"
cp -f "$REPO/payload/yafc/README.txt" "$DEST/yafc-payload/"
cp -f "$REPO/payload/config/camera.conf" "$DEST/yafc-payload/camera.conf"
cp -f "$REPO/toolchain/bin/libyafc.so" "$DEST/yafc-payload/libyafc.so"
# USB mode bits are not required: scripts run with sh and the probe is staged in RAM.
cp -f "$REPO/toolchain/probe/bin/slotprobe" "$DEST/yafc-payload/slotprobe"
rm -f "$DEST"/yafc-payload/hmi/*.fragment
cp -f "$REPO"/payload/hmi/*.fragment "$DEST/yafc-payload/hmi/"
# The Hero artwork is YAFC's own; its digests go into the same payload manifest.
for theme in day night; do
  for state in active activepressed inactive selected selectedpressed; do
    rel=$theme/50x50/parkingfeatures/icon_hero_view_$state.png
    [ -f "$REPO/payload/hmi/icons/$rel" ] ||
      { echo "Missing Hero icon payload/hmi/icons/$rel" >&2; exit 1; }
  done
done
rm -rf "$DEST/yafc-payload/hmi/icons"
cp -R "$REPO/payload/hmi/icons" "$DEST/yafc-payload/hmi/"

# Say what was written, with hashes, so the copy can be checked afterwards.
( cd "$DEST" && sha256sum SyncMyMod/autoinstall.sh yafc-install.sh \
    yafc-payload/libyafc.so yafc-payload/slotprobe yafc-payload/camera.conf \
    yafc-payload/hmi/*.fragment yafc-payload/hmi/icons/*/*/*/*.png \
    tools/apply-hmi-fragments.sh > yafc-payload/SHA256SUMS &&
    cat yafc-payload/SHA256SUMS )
echo
echo "Stick ready for $2. The operation runs on each insertion."
