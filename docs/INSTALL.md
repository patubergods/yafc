# Installing

The installer runs on the unit, under the jailbreak's USB hook. It never runs from a host against
a radio. Everything it needs is on the stick, and it arrives **unarmed**: the stick does nothing
until you create one marker.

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
sh tools/make-usb.sh <mount-point>  # the stick
```

`build-slot.sh` refuses a build that would not be safe in the slot (see [BUILD.md](BUILD.md)).
`make-usb.sh` writes a hash list (`yafc-payload/SHA256SUMS`) covering the library,
probe, configuration, every fragment and every Hero icon, and refuses to overwrite
an armed stick.
It refuses an older slot binary that lacks the view mailbox. Rebuild before staging the stick.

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
  RUN-YAFC-*                    you create exactly one
```

## The six modes

Create **exactly one** marker at the stick root. The dispatcher refuses if it finds more than one.

| Marker | What it does |
|---|---|
| `RUN-YAFC-REHEARSE` | Writes the current slot bytes through the same path, and builds and verifies the HMI image without publishing it or seeding configuration. Do this first. |
| `RUN-YAFC-INSTALL` | Initializes `camera.conf` if absent, installs and probes the library, then builds and publishes the HMI image. |
| `RUN-YAFC-REMOVE` | Deletes the HMI image, then restores the unit's own library and deletes the preserved copy if present. |
| `RUN-YAFC-REMOVE-HMI` | Deletes the HMI image only. The library is untouched. |
| `RUN-YAFC-RECOVER` | Restores the journaled previous state from an interrupted install or remove. Refuses when the journal does not authenticate, a file is not at its recorded digest, or a layer is busy. The marker must be on a fresh stick (the `.running` file from the failed request is on the old stick, which does nothing). |
| `RUN-YAFC-DISABLE` | Writes the kill switch. No mount work. |

On one 2020 Explorer ST with the 10-inch portrait screen, the packaged installer was run:
install, uninstall and reinstall all completed, and the owner saw the front and rear views, the
view selector, Zoomed View, the Hero icon and the "Please wait" cover work after the install.
That is **verified on one radio**. Testers later reported a beta.9 install after removing a
third-party app store and a successful install on SYNC build 26057. These reports do not establish
broad compatibility or verify beta.10 on a radio. `RUN-YAFC-RECOVER`, the DISABLE kill switch
live, rehearsal on a radio, and the QNX items below remain **UNPROVEN**.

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
removed, rehearsal, recover or disabled variant appears within about two minutes of plugging the
drive in, and the dispatcher adds a no-marker or refused message when nothing was armed. Whether
the text appears on every radio is **UNPROVEN** beyond the one radio; the popup itself is
`host-verified` against a fake `utserviceutility`.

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

The dispatcher writes a unique request ID (timestamp format) into the `.running` marker before
starting the installer. Every receipt is per-request: the report directory is
`yafc-install/request-<id>/`, with its own `install.log`, `DONE` and `FAILED`. Every receipt
line includes the request ID, the mode, and the stage it was written at. An old receipt from a
different request never passes for the current one. The marker is consumed (deleted) only after
`DONE` is written; a failed stick keeps its `.running` file and does nothing on reinsertion.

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

1. Renames the marker to `<marker>.running`, so a boot mid-install does not re-run it.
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
retains the journal for `RUN-YAFC-RECOVER` if the rollback cannot be verified. Exit 12 means the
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
image. `rehearse` builds the image without publishing. To undo only the HMI, arm
`RUN-YAFC-REMOVE-HMI`; `RUN-YAFC-REMOVE` removes both the library and the HMI. The public
installer's beta.10 USB image path is **UNPROVEN on a radio**. See [HMI-PATCH.md](HMI-PATCH.md)
and [RECOVERY.md](RECOVERY.md).
