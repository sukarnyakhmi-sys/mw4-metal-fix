# MW4 Apple Silicon Metal 4 Fix (M3 / M4 / M5)

A lightweight, **100% source-only** Metal 4 runtime hook and universal on-the-fly Apple AIR shader patcher that fixes the major Apple Silicon rendering bugs in **Call of Duty: Modern Warfare 4 (SP26)** when running under **CrossOver Preview 27 / D3DMetal 4**.

> **Zero game assets / zero copyrighted shaders included.** Everything is patched dynamically on your own Mac at runtime and cached locally in `~/Library/Caches/mw4-metal-fix/`.

---

## What This Fixes

| Bug on Apple Silicon + D3DMetal 4 | Root Cause | How This Fix Solves It |
|---|---|---|
| **Neon / blocky corrupted water** | D3D12 placed-resource memory aliasing corrupts Apple Silicon lossless framebuffer compression on MSAA/color render targets. | Selective `MTLHeap` color RenderTarget & MSAA unaliasing (keeps hardware framebuffer compression **ON** for non-MSAA RTs, skips depth/3D/tiny textures, auto-scales heap cap to your Mac's RAM). |
| **Black squares / blocks in volumetric fog & sky** | D3DMetal `fast_math` optimizations allow `NaN`/`±Inf` in raymarching & volumetric fog compute shaders; `fast_saturate(NaN)` collapses transmittance to `0.0` (solid black). | Universal on-the-fly AIR sanitizer for `cs_volumetric_forwardplus_accumulate*`, `cs_fog_raymarching*`, `cs_moment_fog*`, `cs_lowpass`, and `GetFogCircleDistance` fog composite shaders. |
| **Missing flashlight & indoor spotlights on M5 (`AGXG17C`)** | Apple M5 / macOS 27 Metal driver/hardware bug where fragment shaders marked `!"early_fragment_tests"` silently drop all `@air.write_texture_3d` writes (`0 / 3240` tiles), starving the spotlight visibility pass. | Automatically strips `!"early_fragment_tests"` from any fragment shader using `write_texture_3d` (exact depth/cone/shadow culling still runs downstream). |
| **HDR orange/blocky volumetric explosion lighting** | `cs_volumetric_forwardplus_scatter_*` packs HDR values into `RGB9E5` `uint32` via `fast_fmax` → `bitcast`, turning NaN/overflows into saturated exponent-31 froxel blocks; `cs_deferred_effect_lighting_*` can also emit NaN. | Zero-overhead output-only finite clamps before RGB9E5 bit-packing + output guards on all `vol_scatter` and `cs_deferred_effect_lighting_*` shaders. |

---

## Compatibility

* **Apple Silicon:** Works on **M3 (`AGXG15`)**, **M4 (`AGXG16`)**, and **M5 (`AGXG17`)** Macs.
  * Shadow heap cap automatically scales to unified memory (`8` heaps on ≤24 GB Macs, `14` on ≤40 GB, `24` on 48+ GB; override with `MW4_SHADOW_HEAP_CAP`).
* **Graphics Presets & D3DMetal Versions:** Because shaders are classified and patched **on the fly** (no hardcoded SHA-256 lists!), it works across **any Volumetric/Graphics preset** and **any D3DMetal 4 build** (including CrossOver Preview 27).

---

## Prerequisites

1. **D3DMetal 4 (`D3DM_MTL4=1`)** — Choose either option:
   * **Option A — CrossOver Preview 27 (Easiest, recommended):** Ships with official **D3DMetal 4.0b3** built in. Just enable **D3DMetal** + **MSync** on your bottle.
   * **Option B — CrossOver 26.3 (Stable):** Stock CrossOver 26.3 ships with older **D3DMetal 3.0**, so you must upgrade its bundled `apple_gptk` to **Apple's official Game Porting Toolkit 4 (D3DMetal 4)** first:
     1. Duplicate `/Applications/CrossOver.app` (e.g., to `CrossOver-GPTK4.app`) so your original signed CrossOver app and auto-updater stay untouched.
     2. Download **Game Porting Toolkit 4 (`Evaluation environment for Windows games`)** directly from [Apple Developer Downloads](https://developer.apple.com/download/all/) (free Apple account; we cannot redistribute Apple's `D3DMetal.framework` here).
     3. Mount the DMG and copy its `redist/lib/external/` and `redist/lib/wine/` into:
        ```bash
        /Applications/CrossOver-GPTK4.app/Contents/SharedSupport/CrossOver/lib64/apple_gptk/
        ```
        *(Make sure `D3DMetal.framework`, `libd3dshared.dylib`, `d3d12core.so`, and `nvngx-on-metalfx.so` are copied over cleanly, then back up your original `apple_gptk/` folder first if you didn't duplicate the `.app`.)*
2. **Base MW4 Mac Compatibility kit** already installed in your `sp26` folder (providing the original `sp26.dylib` which handles camera triangle culling).
3. **Xcode + Apple Metal Toolchain** (needed once to compile `sp26.dylib` and run Apple's `metal-opt` / `air-as` for on-the-fly shader patching):
   ```bash
   xcode-select --install
   xcodebuild -downloadComponent MetalToolchain
   ```

---

## Installation (1 Command)

```bash
git clone https://github.com/sukarnyakhmi-sys/mw4-metal-fix.git
cd mw4-metal-fix
chmod +x install.sh uninstall.sh
./install.sh "/path/to/Call of Duty - Modern Warfare 4 (2026)/sp26"
```

What `install.sh` does:
1. Backs up your existing `sp26.dylib` → `sp26.dylib.stock-v1` (never overwrites an existing backup).
2. Compiles `src/sp26_shader_fix.m` locally (`-arch x86_64`), ad-hoc signs it, and installs it as `sp26.dylib` (it automatically chain-loads `sp26.dylib.stock-v1` at startup).
3. Installs `mw4_patch_shader.py` and your local config to `~/.config/mw4-metal-fix/`.

### Recommended CrossOver Bottle Environment Variables
```ini
"CX_GRAPHICS_BACKEND" = "d3dmetal"
"D3DM_MTL4" = "1"
"D3DM_ENABLE_METALFX" = "1"
"D3DM_SAMPLE_NAN_TO_ZERO" = "1"
"WINEMSYNC" = "1"
"ROSETTA_ADVERTISE_AVX" = "1"
```

---

## First Launch & Verification

* The **first time** a mission loads an unseen fog/lighting shader, there is a brief one-time ~100 ms JIT patch pause; every subsequent launch loads instantaneously from `~/Library/Caches/mw4-metal-fix/`.
* Check the log to confirm everything is active:
  ```bash
  cat ~/Library/Logs/mw4-metal-fix.log
  ```
  You should see `MW4 Metal 4 Universal Fix active`, `JIT PATCHED`, and `PATCHED HIT` entries with zero errors.

---

## Uninstall / Rollback

```bash
./uninstall.sh "/path/to/sp26" --clear-cache
```
Restores your original `sp26.dylib.stock-v1` cleanly in one second.

---

## Troubleshooting

* **16 GB / 18 GB MacBook memory pressure:** Set `MW4_SHADOW_HEAP_CAP=6` in your CrossOver bottle environment variables (default auto-caps at `8` on ≤24 GB Macs).
* **Shaders not patching in log (`JIT SKIPPED`):** Verify `xcrun --find metal` works in Terminal and that `metal-opt`, `air-as`, and `metal-readobj` exist in that directory.
* **Safety:** If any future game update or unknown shader permutation cannot be patched cleanly, the wrapper automatically marks it `.skip` and falls back to the unmodified stock shader — it will never crash the game.

---

## Disclaimer

This repository contains **only original Objective-C and Python source code** created through Metal GPU frame analysis. It contains no copyrighted game files, binaries, shaders, or DRM bypasses. Use only with legally obtained software.
