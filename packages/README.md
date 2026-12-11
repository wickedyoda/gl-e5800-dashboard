# Building the .ipk

This produces a real opkg package (`gl-e5800-dashboard_<version>_all.ipk`)
that can be installed with `opkg install` over SSH, through LuCI's
**System → Software → Upload Package...**, or from the project's opkg feed.

```sh
./build.sh [output-dir]      # default: this directory
```

No OpenWrt SDK or cross-toolchain needed -- everything shipped is pure
Python/shell, nothing to compile. Works with macOS's `bsdtar` and with GNU
tar (Linux, or Git Bash on Windows).

It writes three things:

| file | purpose |
|---|---|
| `gl-e5800-dashboard_<version>_all.ipk` | the package |
| `gl-e5800-dashboard_<version>_all.ipk.sha256` | checked by `install-router.sh` |
| `no_pillow.rgb565` (in the payload) | pre-rendered "Pillow is missing" panel |

**The version must agree in two places.** `control/control` says what opkg
reports; `VERSION` in `src/dashboard.py` says what `--version` and `doctor.sh`
report. `build.sh` refuses to build when they disagree, and the release
workflow refuses to publish when either disagrees with the tag.

**bsdtar and GNU tar spell the flags differently.** The script originally
passed bsdtar's `--format=gnutar --uid=0 --gid=0 --uname=root
--gname=root` unconditionally, which GNU tar rejects outright
(`gnutar: Invalid archive format` -- GNU calls that format `gnu`, and has
no `--uid`/`--uname`, only `--owner`/`--group`). `build.sh` now detects
which tar it has and uses `--format=gnu --owner=root:0 --group=root:0`
for GNU tar. The resulting archive is the same either way: same member
order, root-owned, 755 scripts / 644 `control`, LF line endings.

`Architecture: all` is used deliberately (see `control/control`) since
there's no compiled code -- this isn't tied to `aarch64_cortex-a53`
specifically, only to the GL-E5800's filesystem paths (`/root/dashboard`,
`/etc/init.d/*`) and hardware (framebuffer/touch/backlight/power-key), the
same constraints described in the main README's
[Adapting to another model](../README.md#adapting-to-another-model)
section.

## ipk format gotcha

An `.ipk` looks like it should be an `ar` archive (that's the classic
ipkg/dpkg convention most guides describe: `debian-binary` +
`control.tar.gz` + `data.tar.gz` wrapped in `ar`). **It isn't, on this
opkg build.** It's a plain gzip-compressed tar containing those same three
files, in this order: `debian-binary`, `data.tar.gz`, `control.tar.gz`.
Building it as an `ar` archive makes real opkg reject it with
`pkg_init_from_file: Malformed package file` -- found by pulling a real
`.ipk` from GL.iNet's own feed (`opkg download <pkg>`) and inspecting it
byte-for-byte, after the `ar`-based build failed against the real device.
`build.sh` does it the tar way.

## postinst can't call opkg

opkg holds a single non-reentrant lock for the whole install transaction.
Calling `opkg` for *anything* -- even a read-only `list-installed` -- from
inside this package's own `postinst` deadlocks on that same lock
(`Could not lock /var/lock/opkg.lock: Resource temporarily unavailable`),
which aborts the postinst and leaves the package half-configured. This is
why `python3-pillow` (which conflicts with a file `gl-sdk4-screen-large`
already owns, so it needs `--nodeps` and can't be a normal `Depends`
either) is only *checked for* in postinst (`python3 -c "import PIL"`, no
opkg involved) with an instruction to run `opkg install --nodeps
python3-pillow` by hand if it's missing, rather than installed
automatically from there.

Since 3.3.0 this is only the last line of defence. `install-router.sh` runs
the `--nodeps` install itself before installing the package, `toggle.sh`
refuses to take the stock screen down without Pillow, and `run.sh` shows a
notice on the panel rather than crash-looping back to the stock UI.

## What the scripts do

- **postinst**: checks for Pillow (see above), sets executable bits,
  enables and starts `homebutton` (the power-button watcher -- safe, runs
  independent of which screen UI is active). Does **not** enable or start
  `citydash` / switch the physical screen -- that stays a manual
  `/root/dashboard/toggle.sh on` step, same as the existing manual install
  flow, so installing the package never surprises you with a live UI swap.
- **prerm**: if the dashboard is currently the active screen, switches
  back to the stock `gl_screen` UI first (`toggle.sh off`) before its
  files are removed, so uninstalling can never leave the screen blank or
  crash-looping. Then stops/disables `homebutton`.
- **postrm**: removes the runtime-generated files that were never part of
  the package payload (`config.json`, cached weather/fx JSON, the preview/
  folder) for a genuinely clean uninstall.

Tested end-to-end against a real device for this project (install, remove
while the dashboard was live to confirm the stock-UI fallback, reinstall)
-- not just built and assumed correct.

## The opkg feed

`make-index.py` turns a directory of `.ipk` files into what opkg expects:

```sh
./build.sh ../dist
python3 make-index.py ../dist
python3 ../tests/check-index.py ../dist
```

That writes `Packages`, `Packages.gz`, `VERSION`, `latest.ipk` and
`latest.ipk.sha256` next to the packages. A router then only needs:

```sh
echo "src/gz gl-e5800-dashboard https://raw.githubusercontent.com/<owner>/<repo>/feed" \
  >> /etc/opkg/customfeeds.conf
opkg update
opkg install gl-e5800-dashboard
```

Every `.ipk` that has ever been published stays in the feed: opkg needs the
older entries to recognise a newer version as an upgrade. The index is
regenerated from the real artefacts (control file read out of each `.ipk`,
sizes and hashes computed from the bytes), never from a hand-written list, and
`tests/check-index.py` fails CI if the index and the files disagree.

Output is deterministic (sorted, gzip mtime fixed), so rebuilding an unchanged
feed produces no diff.

## How releases are made

`.github/workflows/release.yml`, triggered by hand (Actions -> release -> Run
workflow):

- leave `version` empty and the build counter steps on: 3.4.01 -> 3.4.02
- set `version` to cut a different line explicitly: a new minor line (3.5.01),
  a re-cut, an emergency fix

The workflow first runs the same lint and security checks a pull request gets
(`.github/actions/checks`), then steps the version with
`packages/bump-version.sh`, then builds **both** packages -- the `.ipk` for
opkg and the `.apk` for OpenWrt 25.12+. Before anything is published it
installs the `.apk` into a real OpenWrt 25.12 userland (`tests/check-apk.sh`)
and runs both installer sandbox tests. Only then does it commit the version
step, tag it, publish the GitHub release with both artefacts and their sha256
sidecars, and refresh the `feed` branch: `Packages` for opkg and `packages.adb`
for apk.

Nothing is built on a developer machine for a release, so a release cannot
drift from the tree it claims to be -- and a release that fails a check does
not exist at all.

`.github/workflows/validate.yml` runs on every push and pull request:
shellcheck, actionlint, `py_compile`, bandit, gitleaks, zizmor, a full build of
both packages, the apk install on OpenWrt 25.12, and the installer sandbox
tests.

## Why the .apk needs its own builder

An `.apk` in the APKv3 format is not a tarball, so `tar` cannot assemble one;
`apk mkpkg` is the only tool that writes it correctly, and OpenWrt's own apk
build ships without it. `packages/build-apk.sh` therefore runs `apk mkpkg`
inside the stock Alpine image (apk-tools 3.0.x, the same generation as 25.12)
and nothing else. Two details learned from real 25.12 packages rather than
guessed: arch-independent packages declare `arch:noarch` (not opkg's `all`),
and repeated `-I depends:` keeps only the last value, so dependencies have to
be one space-separated list.
