# Chromari

A sideloaded iOS browser built on Chromium's Blink engine.

Goal: Chromium's Blink engine on iPhone as a sideloaded app, without Apple's
restricted BrowserEngineKit entitlements. Later: desktop Chrome extensions
(Manifest V3) and a Safari-style UI.

This repo holds only our changes. Chromium itself is checked out by the build
script at the commit in `CHROMIUM_COMMIT` (Chrome 161.0.8217.0).

## Layout

| Path | What it is |
|---|---|
| `patches/0001-ios-blink-unentitled.patch` | Adds the `ios_blink_unentitled` GN arg (see below) |
| `probe/` | BEProbe, a tiny test app that checks the risky assumptions on a real iPhone |
| `scripts/build_chromium.sh` | Checkout + patch + build on a Mac |
| `.github/workflows/probe.yml` | Builds BEProbe on a GitHub-hosted Mac |
| `.github/workflows/chromium.yml` | Builds Chromium on a self-hosted Mac (manual trigger) |

## What `ios_blink_unentitled = true` changes

Apple only grants the `web-browser-engine.*` and `cs.allow-jit` entitlements to
approved EU/Japan browsers. Without them the app can't start helper processes or
JIT-compile JavaScript, so this build:

- runs the renderer, GPU, network and utility code on threads in the app
  (`--single-process`, already the default on tvOS);
- runs V8 with `--jitless`;
- turns off remote CoreAnimation layers, so viz composites each frame into one
  IOSurface, and the web view shows it with `ui::DisplayCALayerTree` (the tvOS
  display path) instead of hosting a `BELayerHierarchy`;
- doesn't build the three BrowserEngineKit app extensions or request their
  entitlements;
- crashes on purpose (`NOTREACHED`) if anything still tries to launch a child
  process.

Costs: no WebAssembly, slower JavaScript, and a crashing page takes down the
whole app. The Blink build targets iOS 26.0 or later.

## 1. Run the probe (no Mac needed)

1. Push this repo to GitHub. The **Build BEProbe** workflow runs on push; you
   can also start it from the Actions tab.
2. Download the `BEProbe-ipa` artifact and install it with SideStore, AltStore,
   Sideloadly or xcross, signed with your Apple ID. Don't use TrollStore or
   LiveContainer for this test: they change which entitlements the app gets,
   which defeats the point.
3. Open BEProbe, tap the blue box and type, tap the grey box and type, then tap
   **Exec JIT**. If it crashes, reopen it.
4. Tap **Copy report** and paste the report back.

## 2. Build Chromium (needs the Mac)

```bash
# First test: the small content_shell browser
scripts/build_chromium.sh content_shell device
# Then the real thing
scripts/build_chromium.sh chrome device
```

Or register the Mac as a self-hosted GitHub Actions runner with the `macOS`
label, then run **Build Chromium (unentitled Blink)** from the Actions tab.

Requirements: macOS 15.6+ with Xcode 26+, about 200 GB free, and many hours for
the first build.

## Status

- [x] Unentitled patch written (not compiled yet)
- [x] Probe app written (not compiled yet)
- [ ] Probe results from a real iPhone
- [ ] First `content_shell` build
- [ ] Desktop extension system (MV3)
- [ ] Safari-style UI
