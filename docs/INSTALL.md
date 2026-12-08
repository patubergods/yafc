# Installing

The installer runs on the unit under the jailbreak's USB hook. Each package selects its operation
and starts it on insertion, without an arm marker. Reinsertion after success starts it again.

This page describes the unreleased source tree. Published beta.10 ZIPs retain their original
marker-based interface; follow their bundled instructions instead.

Just want a file to put on a USB drive, with no build? Start at
[EASY-INSTALL.md](EASY-INSTALL.md); this page is the detail behind it.

Use is at your own risk, with no warranty, no support and no liability. See [SAFETY.md](SAFETY.md).

YAFC 0.1.0-beta.10 is the Final Beta; install and use it at your own risk. A working beta.9
install does not need reinstalling. Before installing, remove other fullscreen camera mods and
third-party app stores with their documented uninstallers, then restart SYNC. They have shown
install conflicts. Stop if clean removal cannot be verified; do not force removal or manually
delete their files.

## Build

```
sh toolchain/build-slot.sh          # toolchain/bin/libyafc.so
sh toolchain/probe/build-probe.sh   # toolchain/probe/bin/slotprobe
sh tools/make-usb.sh <mount-point> install  # source-built install stick
```

`build-slot.sh` refuses a build that would not be safe in the slot (see [BUILD.md](BUILD.md)).
`make-usb.sh` writes a hash list (`yafc-payload/SHA256SUMS`) covering the library,
probe, configuration, every fragment and every Hero icon. It refuses an older slot binary that
lacks the view mailbox. Rebuild before staging the stick.

## The stick layout

```
<stick>/
  SyncMyMod/autoinstall.sh      the dispatcher the USB hook runs
  yafc-install.sh               the installer
  yafc-payload/libyafc.so       the slot library
  yafc-payload/slotprobe        the loader probe
  yafc-payload/camera.conf      the default configuration
  yafc-payload/hmi/*.fragment   the on-screen edits
  yafc-payload/hmi/icons/       YAFC's Hero icon artwork (ten PNGs)
  yafc-payload/SHA256SUMS
  tools/apply-hmi-fragments.sh
  yafc-operation                selected operation
```

## The six modes

Use `sh tools/make-usb.sh <mount-point> <mode>` to assemble a source-built stick. Insertion runs
the selected mode immediately, including again after success. Release ZIPs provide only
`install` and `remove`. Use a clean drive for each operation.

| Mode | What it does |
|---|---|
| `rehearse` | Writes the current slot bytes through the same path, and builds and verifies the HMI image without publishing it or seeding configuration. Do this first. |
| `install` | Initializes `camera.conf` if absent, installs and probes the library, then builds and publishes the HMI image. |
| `remove` | Deletes the HMI image, then restores the unit's own library and deletes the preserved copy if present. |
| `remove-hmi` | Deletes the HMI image only. The library is untouched. |
| `recover` | Restores the journaled previous state from an interrupted install or remove. Refuses when the journal does not authenticate, a file is not at its recorded digest, or a layer is busy. Use a fresh stick after restarting SYNC; preserve the failed stick. |
| `disable` | Writes the kill switch. No mount work. |

On one 2020 Explorer ST with the 10-inch portrait screen, the packaged installer was run:
install, uninstall and reinstall all completed, and the owner saw the front and rear views, the
view selector, Zoomed View, the Hero icon and the "Please wait" cover work after the install.
That is **verified on one radio**. Testers later reported a beta.9 install after removing a
third-party app store and a successful install on SYNC build 26057. These reports do not establish
broad compatibility or verify beta.10 on a radio. Authenticated recovery, the DISABLE kill switch
live, rehearsal and the marker-free interface on a radio, and the QNX items below remain **UNPROVEN**.

**UNPROVEN:** the following QNX behaviours on a radio:
- the `DL_DEBUG=libs` loader trace format used by the probe;
- `dladdr` returning the expected paths for GOT symbols;
- the `-o before` mount flag arranging image layers in the expected order;
- the file-image mount listing (`mount` output for loopback-backed images);
- the second read-only inspection mount of the built image;
- busy layers after a restart, when the installer replays the mount list.

### On-screen notices and logs

Both the dispatcher and the worker show a message on the radio through the `utserviceutility`
popup, best effort and bounded to 5 seconds; it never changes the outcome. A success, failure,
removed, rehearsal, recover or disabled variant may appear within about two minutes of plugging the
drive in; the dispatcher also reports refusals. Whether the text appears on every radio is
**UNPROVEN** beyond the one radio; the popup itself is `host-verified` against a fake `utserviceutility`.

The receipts are in `yafc-install/` at the stick root: `DONE`, `FAILED`, `install.log`,
`request-<ID>/` (its own `install.log`, `probe.out`, `probe.err`, `DONE` or `FAILED`) and
`seen.log`, one line per plug-in. See [TROUBLESHOOTING.md](TROUBLESHOOTING.md).

### The unowned-stock digest limit

Only the one recorded stock build of `libRCN_DiagnosticsLib.so` is accepted as an unowned slot
preserved copy is never adopted. A regular, non-symlink preserved copy with that same recorded
stock digest is renamed to `libRCN_DiagnosticsOld2.so` when that name is absent, and a fresh
byte-verified stock backup replaces it before the transaction. The renamed file stays on the unit
and is restored if the replacement cannot be completed. An unknown preserved file or an existing
`Old2` is refused. Other firmware or units are refused until their stock digest is independently
verified and added here. This is one radio's build.

### Shadowing-overlay refusal

Before any write, the installer inspects every other `overlay*.img` file under `/fs/images`.
Each is mounted read-only for the duration of the check. If any provides or obscures
one of the four QML target files, one of the ten Hero icon files, the slot library
path, or the preserved-copy path, the installer refuses. An overlay that shadows a
YAFC target cannot be installed beside it.
The inspection mount is read-only and is unmounted before any write begins.

### Request-ID receipts

The dispatcher writes a unique request ID into internal `yafc-install/request.running` state before
starting the installer. Every receipt is per-request: `yafc-install/request-<id>/` has its own
`install.log`, `DONE` and `FAILED`. Each receipt line includes request ID, mode and stage. An old
receipt never proves the current request succeeded. Success clears the internal state; failure or
interruption retains it and blocks further runs on that stick.

### The session/ready handshake

The camera library writes `/fs/tmpfs/yafc-session` (`PID.monotonic_sec.monotonic_nsec;`) at
start. The HMI popup reads that session on entry and prefixes every mailbox record to
`/fs/tmpfs/yafc-view` with it: `<session><seq>;<compose>;<16 rects>`. The library echoes the
accepted record in `/fs/tmpfs/yafc-ready` after a successful Screen post with verified
geometry. The popup takes its layout from `camera.conf` without waiting for a session and
renews the record every 100 ms while shown; a ready file confirms an accepted record but is
not a gate. On hide it writes a `compose=0` record and halts its poll until shown again.

A ready file proves that `screen_post_window` returned success and the compositor accepted the
geometry properties. It does **not** prove that the display painted the result, that a late-created
bay ever appeared, or that the HMI render thread is not stalled. A QML timer stall is not
detected by the native. The library's lease expires locally after `LEASE_MS` with no atomic
cross-process liveness proof. `DISABLE` prevents new requests but does not kill an active lease.

## What the installer does, in order

1. Creates internal request state so an interrupted operation is not repeated on the same stick.
2. Reads the stick layout: the payload at the stick root.
3. Refuses if the base device or the recovery scripts do not check out.
4. Unmounts the image layers in the captured `/fs/mp` stack, leaving the base device.
5. On install, copies the staged config to `/fs/rwdata/yafc/camera.conf` only if it is absent.
   An existing configuration and any `DISABLE` marker stay intact.
6. On install, preserves the unit's own library as `libRCN_DiagnosticsOld.so` if needed, writes
   the new library and checks the loader probe. A probe failure restores the stock library.
   Rehearsal writes the current slot bytes instead and does not run the installed-pair probe.
7. With the overlays still unmounted, stages the four stock QML files, applies the complete set
   of fragments, and builds and reads back the image under `/fs/tmpfs/yafc-hmi`. The image
   preserves each path under `fordhmi/qml/`.
8. On install, copies the verified image to a temporary file in `/fs/images` outside the boot
   glob, verifies and syncs that copy, then atomically renames it over
   `/fs/images/overlay_00--yafc.img`. Rehearsal writes nothing to `/fs/images`.
9. Replays and checks the mount list, excluding the YAFC layer if removal deleted it.
   Checks the recovery scripts again before writing the receipt.

Install is all-or-nothing. The slot library is written and probed only after the journal is
persisted and before the image is published. A failure before the slot write (exit 8 for a missing
stock file, 9 for fragment refusal, 10 for image build or read-back) leaves the slot untouched.
A failure after the slot write causes a rollback to the journaled previous library bytes, or
retains the journal for authenticated recovery if the rollback cannot be verified. Exit 12 means the
image could not be published after a successful probe; the slot is rolled back. There is no
"library installed but HMI not published" state. `DONE` is never written after a failure.

A fresh image enters the mount list at the next boot. On upgrade, if the old image path was
already mounted, replay mounts the replacement at that path. Reboot to reload the HMI and library.
Another image sorting earlier in the boot `overlay*.img` list can shadow the YAFC files.

## The receipts

- `yafc-install/install.log` - what happened, line by line.
- `yafc-install/DONE` - the mode finished and the checks passed.
- `yafc-install/FAILED` - it stopped; the log says why and what was left in place.

## After the install

After successful install, remove the USB when prompted for the optional automatic restart. The
optional screen identifies the YAFC release and shows progress at transaction phases; percentages
are milestones, not time estimates. On failure it sends an error notice and shows a popup with the
log location. If the progress screen is unavailable, use the success popup and reboot manually
(Power + Seek-Right). Failure never triggers an automatic restart. Check the matching request
receipt and the camera with the vehicle stationary. If the picture is wrong, use
`/fs/rwdata/yafc/DISABLE` and restart as described in [RECOVERY.md](RECOVERY.md). The optional
screen and automatic restart are **UNPROVEN** on a radio.

## The on-screen edits

`install` applies the fragments to copies of the unit's own four stock files and publishes the
image. `rehearse` builds the image without publishing. Use a source-built `remove-hmi` stick to
undo only the HMI; the uninstall package removes both library and HMI. The public installer's
beta.10 USB image path is **UNPROVEN on a radio**. See [HMI-PATCH.md](HMI-PATCH.md)
and [RECOVERY.md](RECOVERY.md).
