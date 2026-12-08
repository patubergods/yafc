# Dispatcher

`yafc-dispatch.sh` is installed as `<USB>/SyncMyMod/autoinstall.sh`, the file the jailbreak's USB
hook runs on every insertion. The package's `yafc-operation` selects its operation, so inserting
the stick starts work without an arm marker.

## What it does

1. Derives the stick root from its own path: `<USB>/SyncMyMod/autoinstall.sh`.
2. Reads the fixed `yafc-operation` descriptor. Release packages select `install` or `remove`;
   source-built sticks can select the developer modes below.
3. Refuses a missing or invalid operation, missing worker, or a retained request from an earlier
   failed or interrupted run. Refusals are recorded in `yafc-install/seen.log`.
4. Creates a unique request ID, `yafc-install/request-<ID>/`, and internal state at
   `yafc-install/request.running`, then starts the worker. A successful request clears the state;
   every later insertion starts another request. Failure or interruption keeps the state and blocks
   repeats on that stick.

| Mode | What the worker does |
|---|---|
| `rehearse` | rewrite the current slot bytes under the journal; build and read back the HMI image without publishing, owning or initializing config |
| `install` | build and read back the HMI image, initialize missing `camera.conf`, journal the previous state, write the stock copy and YAFC's library, probe the pair, publish the image and record ownership |
| `remove` | put the authenticated stock library back, delete the owned preserved copy and the owned HMI image |
| `remove-hmi` | delete the owned HMI image only; the library is untouched |
| `recover` | restore an interrupted request's journaled previous state, only if the journal and every file authenticate |
| `disable` | write the kill switch only; touches nothing under `/fs/mp` |

The worker refuses, with nothing changed, when the slot is not the recorded stock build and no
YAFC ownership record matches it, when a `libRCN_DiagnosticsOld.so` or `overlay_00--yafc.img`
exists that YAFC did not record as its own, when another boot overlay provides one of the four
QML targets, the slot or the preserved name, when a pending journal exists (except `recover`),
and when the mount stack holds anything but one `/dev/hdNtM` base partition and read-only
`/fs/images` overlays. The one other mount allowed below `/fs/mp` is the unit's own
`/fs/images/station_logos.img` (read-only, at `/fs/mp/resources/station_logo/Logo`). The worker
unmounts it before popping the layers and mounts it back last, with the stock options
`-b -r -t qnx6 -o snapshot=0,noatime`. The base partition is detected, not assumed. On a refusal
the full `mount` table is written to `install.log`.

The install is all or nothing. An HMI refusal (missing fragment, stale or duplicate anchor,
missing stock file, image build or read-back failure) stops before the slot is written. A failure
after the journal is written rolls back to the journaled bytes and mount order, or keeps the
journal and says so. Exit codes: 3 refused, 4 write or probe failure, 5 mount order or retained
journal, 6 recovery script changed, 8 missing stock file, 9 applier refusal, 10 image build or
read-back, 12 image publish or delete. **UNPROVEN on a radio.**

## Receipts

Each line names the request ID, the mode and the stage it was written at.

- `yafc-install/request-<ID>/install.log`, `DONE` or `FAILED`, and `probe.out`/`probe.err` for an
  install: this request only. `yafc-install/install.log`, `DONE` and `FAILED` collect the same
  lines across requests.
- `DONE` - the mode finished and every check passed. Match its request ID to the request directory.
- `FAILED` - it stopped; the receipt says whether the previous state was verified after a
  rollback or the journal was retained. Internal request state blocks repeats after failure.
- `yafc-install/seen.log` - dispatcher diagnostics, including refusals.

## On-screen notices

The dispatcher and the worker can show a message on the radio through the `utserviceutility`
popup, best effort and bounded to 5 seconds; it never changes the outcome. The text file is
`/fs/tmpfs/yafc-popup.txt` (`YAFC_POPUP_TEXT` overrides it for tests).

For an admitted normal install or remove, an optional FMods `instutility` screen may show
progress using `/fs/tmpfs/status`. Only verified success with the per-request receipt persisted
and flushed can reach the remove-USB prompt and `REBOOT`, after observation that the actual USB
root was removed. Failure, interruption, timeout, unavailable USB observation and other modes
never request automatic restart. If the screen cannot take over, the existing popup and manual
restart remain the fallback. This screen and automatic restart are **UNPROVEN** on a radio.

- Success: "YAFC installed. Restart SYNC (hold Power and Seek-Right) to finish." There are
  removed, rehearsal, recover and disabled variants.
- Failure: "YAFC install failed. See yafc-install/install.log on the USB stick."
- A retained request or invalid package is refused; inspect the dispatcher log.

Expect a message within about two minutes of plugging the drive in (install measured about 40 s to
2 min). If no message appears, the logs still say what happened. The popup is `host-verified`
against a fake `utserviceutility`; whether the text appears on every radio is **UNPROVEN** beyond
the one radio.

## Where the logs are

All in `yafc-install/` at the stick root: `DONE` (success receipt lines), `FAILED` (failure
receipt with the reason), `install.log` (full timestamped log of every run), `request-<ID>/` (one
folder per run with its own `install.log`, `probe.out`, `probe.err`, and `DONE` or `FAILED`), and
`seen.log` (dispatcher diagnostics). `yafc-install/request.running` remains after a failed or
interrupted request and blocks repeats. After success, reinserting the stick starts the selected
operation again.

## Interrupted requests

The journal lives in `/fs/rwdata/yafc/installer-pending/`. While it exists every mode except
`recover` and `disable` is refused. Restart the unit (that clears the RAM lock and remounts the
boot images; it does not undo a file write), and preserve the failed stick and its receipts.
Build a fresh recovery stick with `sh tools/make-usb.sh <mount-point> recover` and insert it.
Recovery restores the journaled slot, preserved copy, image and ownership record and the recorded
mount order only when every current file is at its recorded previous or planned bytes. Otherwise
it changes nothing and keeps the journal for manual recovery. See [RECOVERY.md](../docs/RECOVERY.md).
