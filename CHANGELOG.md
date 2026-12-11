# Changelog

## 3.4.01 — apk packages and releases cut by CI

- Releases are cut by running the `release` workflow in Actions. The version
  steps automatically (3.4.01 -> 3.4.02) unless one is given, so cutting a
  release is one click and cannot skip a number.
- Both artefacts are built and published: `.ipk` for opkg (OpenWrt 24.10 and
  older) and `.apk` for OpenWrt 25.12 and newer.
- `install-router.sh` detects opkg or apk and installs with whichever the
  firmware has; `--feed` writes the matching repository line.
- CI now also runs actionlint, bandit, gitleaks and zizmor, and installs the
  `.apk` into a real OpenWrt 25.12 userland; a release cannot publish unless
  all of it passes.

## 3.3.0 — installing and upgrading

No panel changes. This release is about getting the dashboard onto a router
without tripping over the things that used to trip people up.

**Install in one command, from the router**

`install-router.sh` is new. It runs on the device with nothing but busybox and
opkg — no laptop, no clone, no `scp -O`:

```sh
wget -qO- https://raw.githubusercontent.com/wickedyoda/gl-e5800-dashboard/main/install-router.sh | sh
```

It checks the model and free space, reads the dependency list out of the
package's own control file, installs Pillow's `--nodeps` workaround *before*
the package, verifies the download against its sha256, installs, and tells you
what to do next. `--switch`, `--uninstall`, `--doctor`, `--feed`, `--dry-run`,
`--version X.Y.Z` and `--force` are supported.

**An opkg feed, so upgrades are `opkg upgrade`**

GitHub Actions now builds every release, attaches the `.ipk` and its checksum,
and publishes a `Packages` index to a `feed` branch. A router needs two lines
to install and upgrade by name for good (see the main README).

The installer reads the feed when it exists and falls back to the release asset
when it does not, so a fresh fork works before anyone has published a feed
branch.

**Pillow can no longer take the screen down**

- `toggle.sh on` refuses to disable the stock UI when Pillow (or numpy) is
  missing, and prints the exact command to fix it.
- `run.sh` shows a pre-rendered notice on the panel instead of burning its
  three crash strikes and silently handing the screen back to stock.
- `doctor.sh` reports every missing package and device path in one pass.

**`install.sh` rewritten for the laptop**

`--host`, `--port`, `--user`, `--key`, `--ipk`, `--switch`, `--uninstall`,
`--doctor`, `--feed`, `--dry-run`, `--version`, `--force`. It builds the
package, copies it with dropbear-compatible flags, and hands the work to
`install-router.sh` over stdin — one implementation of the install logic, not
two that can drift apart.

**`--version`, and no more silent flag swallowing**

`dashboard.py --version` and `--help` answer before numpy and Pillow are
imported, so they still work on a router where those are missing. An unknown
flag is now rejected with exit code 2 instead of falling through to the live
framebuffer loop.

**Build and release are verified, not assumed**

- `build.sh` refuses to build when `control/control` and `src/dashboard.py`
  disagree about the version, and writes a sha256 sidecar.
- `make-index.py` generates the feed index from the built artefacts.
- CI runs shellcheck, `py_compile`, the `--version`-before-imports check, a
  package build, an index consistency check, and two sandboxed installer tests
  that exercise download, checksum failure, install, feed registration and
  uninstall without any hardware.
- The release workflow refuses to publish when the tag, the package version and
  the code version disagree.

## 3.2.1

OpenClash Flush DNS, cellular control through GL.iNet's own RPCs, status-bar
polish, power-screen fixes. See the release notes on GitHub.

## 3.2.0

SIM bands and carrier aggregation, speed test, battery in the header,
WireGuard and Wi-Fi fixes, much less rendering lag.

## 3.1.0

SMS inbox, WireGuard control, larger SIM toggles.

## 3.0.0

Weather day detail with air quality, CJK rendering for OpenClash node names,
connecting spinners.

## 2.0.0

Real Wi-Fi toggle fix, 5 GHz/6 GHz band control, split Reboot/Shutdown.

## 1.1.0

Monitor panel, LuCI-installable `.ipk`.
