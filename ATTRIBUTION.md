# Third-Party & Upstream Attribution

MOONSHINE is free and open-source software distributed under the GNU General Public License v3.0 or later ([LICENSE](LICENSE)).

In addition to MOONSHINE's original engineering (Wave 1–5 SM 6.6 shader replacements, Native PC shader-replace parity, PS5 Pro DualSense USB+BT haptics/adaptive-triggers/gyro/speaker stack, dedicated RP server & modding SDK, minimal 2-theme launcher, and Fat-LTO release pipeline), MOONSHINE builds upon and selectively integrates GPL-3.0-or-later code, shader optimizations, and fixes from the following upstream open-source projects and contributors:

## Upstream Foundations
- **VODKA / VODKA Continued** (`skuzadev`, `ClemEsBot1/vodka-continued`, and contributors, GPL-3.0-or-later): base D3D12 translation layer, shader compiler/translator (`larp-shader`, `larp-gpu`), HLE/loader, launcher foundation, and native integration.
- **Hustler** (`CoinTosser` and contributors, GPL-3.0-or-later): native Windows PC renderer (`hustler-pc`), offline shader pack/executable builder, input, audio, and system layers (see [`native/NOTICE.md`](native/NOTICE.md)).
- **Darner** (`TrustNo1` / `trustno1-coder` and contributors, GPL-3.0-or-later): native DLSS/Frame Generation/Reflex integration, layout/barrier scratch reuse, short-address range indexing, and stability guards.
- **larp-more-better (LMB)** (GPL-3.0-or-later): stability and crash guards, DualSense features, weather fixes, and ray-tracing / Ray Reconstruction improvements.

## Cherry-Picked GPL-3.0-or-Later Upgrades from Tequila v0.8.2 (`recompdev/tequila`, commit `dc9231d`)
MOONSHINE v0.11.0 retains its own core architecture while integrating the following GPL-3.0-or-later improvements and shader replacements from **Tequila v0.8.2** (`recompdev`, `Xmarc` / `Marc Mas`, `thefrizzynero`, and its upstream contributors):

- **Promoted SM 6.6 & HLSL shader library** (`shaders/replace/`): 52 promoted SM 6.6 shaders (49 unique + 3 tighter overlapping), 90 non-promoted HLSL optimizations, and shared `.hlsli` headers from Tequila v0.8.2 (combined with MOONSHINE's own 6 exclusive promoted shaders and 15 Wave 1–5 superior overlapping promoted shaders for 73 active promoted SM 6.6 shaders total).
  - Includes **jorjanion**'s RTX 50 cloud-shadow bounds guard in `gather_classified` (Ememas07/tequila #9, GPL-3.0-or-later).
  - Includes **Beer** (`Beer-XOF`), **Fidelity** (`808squigg`), **Darner** (`TrustNo1`, `Volteone`, `HissingCat`), and **pixzl** GI/shadow/reflection shader refinements credited in Tequila v0.8.2.
- **`NtGetNextThread` thread enumeration** (Tequila #209, **mayathaim-hue**, GPL-3.0-or-later): replaces system-wide `CreateToolhelp32Snapshot(TH32CS_SNAPTHREAD)` polling with per-process `NtGetNextThread` (with Toolhelp fallback) in `native/crates/larp-loader/src/stacks.rs`, `crates/larp-loader/src/stacks.rs`, `crates/larp-gpu/src/driver_threads.rs`, and `pipeline/make.rs`, eliminating 140–340 ms memory-mapping stalls.
- **16× Anisotropic Filtering on Native static samplers** (Tequila #93 / VK v0.9.2, GPL-3.0-or-later): `WIDE` static sampler slots appended after `ORDER` in `native/crates/hustler-pc/src/render/sampler_places.rs`, `samplers::programs_finer()`, and `rootsig::static_samplers()`.
- **64-entry per-recorder L1 program cache & 8-shard PSO map** (Tequila #80, **recompdev**, GPL-3.0-or-later): adapted onto MOONSHINE's `hustler-pc` (`objects::freed()`, sharded `Programs::by_object`, and lock-free/atomic-free `Recent` L1 cache in `programs.rs` & `recorder.rs`).
- **2 GiB frame-data arena window-boundary split** (Tequila #224, **dotab**, GPL-3.0-or-later): `split_window_runs()` in `native/crates/hustler-pc/src/render/space.rs`.
- **File-texture heap compaction under severe fragmentation** (Tequila v0.8.2, **recompdev**, **Marc Mas**, **thefrizzynero**, GPL-3.0-or-later): `SEVERE_HOLES` threshold in `native/crates/hustler-pc/src/render/files_card.rs`.
- **Configurable swap-chain back-buffer count** (`LARP_SWAP_BUFFERS` / `LARP_SWAPCHAIN_BUFFERS`, adapted from VK v0.9.0 / Tequila, GPL-3.0-or-later) in `native/crates/hustler-pc/src/render/screen.rs`.

## Third-Party Libraries & Tools
- **D3D12 Memory Allocator (D3D12MA)** by AMD (MIT).
- **VIrage** (`VIrage-bench/VIrage`, GPL-3.0-or-later): headless benchmark harness used for A/B verification.
- **Opus**, **libdeflate**, **BCPack**, and other bundled crates retain their original licenses as documented in `native/NOTICE.md` and `native/THIRD-PARTY-LICENSES.txt`.

All combined work is distributed under the GNU General Public License v3.0 or later. Complete corresponding source code is maintained in this repository.
