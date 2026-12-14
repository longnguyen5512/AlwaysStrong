# AGENTS.md

This file provides guidance to Antigravity and other AI coding agents when working with code in this repository.

## Overview

AlwaysStrong is a Magisk/KernelSU/APatch module that bundles an attestation engine (TEESimulator-RS by default) with Play Integrity Fork/Fix to reach a `STRONG` Play Integrity verdict. This checkout is `longnguyen5512/AlwaysStrong` (`origin`), forked from `gitlab.com/Evokerr/AlwaysStrong` (`upstream`). It is used in the Pixel 5 / Android 17 stack in `../pixel5-root-suite/`, which installs the **inject** build. The fork's main addition is Android 17 keystore2 compatibility, described under `vendor/` below. User-facing docs: `README.md` and `docs/ADVANCED.md`.

## Build

`build.sh` doesn't compile anything. It **assembles** module zips into `out/`: it downloads or picks up upstream release zips, lifts specific files out of them, overlays this repo's scripts, and repackages. All build output (`build/`, `out/`, `*.zip`) is git-ignored, **except** `vendor/TEESimulator-RS-*-Release.zip`.

```bash
./build.sh                       # every PIF line with the default tee engine
./build.sh --variant inject      # just the line the Pixel 5 setup uses
./build.sh --engine teesim|trickystoreoss
./build.sh --tee-file PATH       # use a local engine zip, skip the download
./build.sh --clean
```

`scripts/update-upstream.sh` (dry run by default, `--apply [--build]`) bumps the upstream pins: the TEESimulator-RS pin in `build.sh` and `PIF_TAG`/`PIF_ASSET` in each `module-variants/<line>/build.conf`. `scripts/bump-release.sh` prepares a release. CI lives in `.github/workflows/` (native, nightly, release, upstream-update) and `.gitlab-ci.yml`. There are no unit tests. Verify on a device with a Play Integrity checker, Key Attestation, and Duck Detector.

## Layout and build model

Two independent axes produce the output zips:
- **Variant** (Play Integrity line): `module-variants/{fork,inject,nopif}/`. Each has a `build.conf`, which is sourced by `build.sh` and holds the upstream pin, which files to lift (`PIF_FILES`/`PIF_REQUIRED`), and which paths to rewrite. It may also have a `module.prop.override` and a `ship/` folder whose files are overlaid onto `module/`. Put behaviour that differs between lines in the variant folders, not in `module/`.
- **Engine** (keystore attestation backend): `attest/{tee,trickystoreoss,teesim}.sh`. The selected script is copied in as the module's `attest.sh` and holds the engine-specific install/start logic. `tee` and `trickystoreoss` read `/data/adb/tricky_store/`. `teesim` uses `/data/adb/teesim/config.json`, which the module bridges for it.

`module/` holds everything shared: `customize.sh` (install, the conflicting-module removal list, `/data/adb/tricky_store` config), `service.sh`/`post-fs-data.sh`, `action.sh` (keybox and PIF fetch via `keybox_fetch.sh` and `pif_native_fetch.sh`), `common_func.sh`, the prop and spoof helpers, `daemon`, and `webroot/` (the WebUI).

`native/{asfetch,watcher}` are Rust helpers. Their per-ABI binaries are **committed** under `native/*/prebuilt/`, so `build.sh` needs no Rust. After changing `native/*/src`, rebuild them with `scripts/build-asfetch.sh` / `scripts/build-watcher.sh` (needs cargo-ndk and `ANDROID_NDK_HOME`).

## vendor/ (patched TEESimulator-RS)

`build.sh` bundles the newest `vendor/TEESimulator-RS-*-Release.zip` for the `tee` engine instead of downloading the upstream release. That zip is upstream `v6.0.1-307` plus the cherry-picked PRs and fixes recorded in `vendor/teesimulator-rs-v6.1.0-319.patch`. Under GPL-3.0 that patch is the authoritative corresponding source, and `vendor/README.md` explains how to regenerate it. The two fork-local patches, `teesimulator-rs-android17-keystore2.patch` and `teesimulator-rs-strongbox-keybox-guard.patch`, are **already baked into `classes.dex` inside that zip**. If you change one of these patches or replace the zip, you must rebuild TEESimulator-RS with the patches applied, replace the zip, and update `vendor/README.md`.

The Android 17 keystore2 invariant: keep the real `keystore2` `EX_SERVICE_SPECIFIC` replies untouched, and synthesize errors in the Rust format (`Error::Rc(r#KEY_NOT_FOUND)`, `Error::Rc(r#PERMISSION_DENIED)`). Duck Detector compares these strings.

## Device-side notes (Pixel 5)

After an install or update, run the module Action (`ksud module action tricky_store`) to fetch `keybox.xml` and `pif.prop`. Make sure `/data/adb/tricky_store/boot_key.bin` is not all zeros, and that the packages to attest are listed in `target.txt`. Pixelify-Next must not spoof GMS, Vending, or Duck Detector, because this module owns attestation for them.
