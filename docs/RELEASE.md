# Release

How the two ready-made zips are built and published. The build script does not run on a radio, and no zip
is ever committed: `dist/` is ignored, and the zips are attached to a GitHub release.

This page describes unreleased source behavior. Published beta.10 assets retain their original
marker-based interface and are not replaced by these changes.

## What comes out

| File | Selected operation | What the reader gets |
|---|---|---|
| `YAFC-<version>-install.zip` | `install` | installs the library and HMI overlay |
| `YAFC-<version>-uninstall.zip` | `remove` | removes the HMI overlay and restores the unit's own library if preserved |
| `SHA256SUMS` | - | the two hashes |

The zip root **is** the stick root: `SyncMyMod/`, `yafc-install.sh`, `yafc-payload/`, `tools/`,
`START-HERE.txt`, `YAFC-VERSION` (the release label recorded in the request log), `yafc-operation`,
and `DISCLAIMER.txt` when `docs/DISCLAIMER.md` exists. Unzip directly onto a clean USB drive root.
Each insertion starts the selected operation; a successful operation can run again on reinsertion.
Failed or interrupted requests leave internal state that blocks repeats on that stick.

## Build

```
sh tools/make-release.sh              # version from git describe, else the date
sh tools/make-release.sh 0.3.0        # or name it
```

Needs WSL Ubuntu with the cross toolchain ([BUILD.md](BUILD.md)) and `python3`. It runs
`toolchain/build-slot.sh` (which lints) and `toolchain/probe/build-probe.sh`, stages each variant
with `tools/make-usb.sh` in a fresh scratch directory, and writes the zips plus `SHA256SUMS` into
`dist/`. The scratch directory is removed.

A leftover rehearsal zip for the same version is removed. Developer modes are available on a
source-built stick; there is no rehearsal download.

The zips are byte-for-byte reproducible for one version: entries are sorted, timestamps are
fixed, entries are stored rather than compressed, and modes are normalised. Two runs give the
same `SHA256SUMS`. Each zip carries every source fragment and all ten original Hero icon
PNGs; `tools/test-make-release.sh` compares their bytes with the source. `YAFC_SKIP_BUILD=1`
with `YAFC_LIB` and `YAFC_PROBE` replaces the native payload with stub files and exists for the
host test only; never publish a build made that way.

## Checklist before attaching anything

1. Every host suite is green, from the repository root in WSL:

   ```
   sh toolchain/test/run-host-test.sh /tmp/ht
   sh tools/test-apply-hmi-fragments.sh
   sh toolchain/probe/test-emulated.sh
   python3 -I tools/test-install.py
   sh tools/test-make-release.sh
   ```

2. The forbidden-token scan finds nothing (private names, user paths, addresses):

   ```
   grep -rInE '\bpat\b|PAT_|pat-rvc|patcam|/home/|/Users/|/mnt/c/' . \
     --exclude-dir=.git --exclude=test-make-release.sh --exclude=RELEASE.md

   ```

   The two excluded files are the scan itself: they have to spell the pattern out.

3. `START-HERE.txt` in each zip opens with the unofficial beta, AS IS, risk, warranty and no-support
   warning. Before the steps, it states the install-only prerequisite: remove other fullscreen camera
   mods and third-party app stores with their documented uninstallers, restart SYNC, and stop if clean
   removal cannot be verified. It forbids forced or manual deletion. It describes the limited
   development-vehicle history, the two-minute message, logs
   in `yafc-install/`, recovery guidance and the bug-report-only issue page. The packaging test checks
   this wording in both variants; read both as well.
4. The hashes are reviewed, not just generated: `cat dist/SHA256SUMS`, then build again and
   compare the file.
5. `git status` shows source changes only. No zip, no `dist/`, no built binary.
6. The release is created with `--prerelease`, so it is marked as a beta and not as a stable
   build.

Tags are named `v<major>.<minor>.<patch>-beta.<n>`; the version string in the zip names is the
same without the leading `v`, for example tag `v0.1.0-beta.10` with
`YAFC-0.1.0-beta.10-install.zip`.

## Publish

Attach the zips to a release. Do not commit them.

```
gh release create v0.1.0-beta.10 \
  dist/YAFC-0.1.0-beta.10-install.zip \
  dist/YAFC-0.1.0-beta.10-uninstall.zip \
  dist/SHA256SUMS \
  --title "YAFC 0.1.0-beta.10 — Final Beta" \
  --prerelease \
  --notes-file release-notes.txt
```

The tag and the version in the file names must match. Write release notes before publishing:
identify the unofficial beta as AS IS, with no warranty, express or implied, at the user's own
risk and with no support. Any issue tracker is for bug reports only. Include the install-only
conflict prerequisite above, and say a working beta.9 does not need reinstalling.

Distinguish the development-vehicle history from tester reports: beta.9 installed after one
third-party store was removed, and another tester reported a successful install on SYNC build
26057. These are reports, not controlled verification or broad compatibility evidence. Do not
claim they prove the exact beta.10 zips ran on a radio. Link the disclaimer and installation guide.