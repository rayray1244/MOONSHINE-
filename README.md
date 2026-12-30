<div align="center">
  <img src="launcher/public/brand/icon.svg" alt="MOONSHINE" width="108" height="108" />
  <h1>MOONSHINE</h1>
  <p><b>100% Lossless 4K Direct3D 12 Runtime · Turbo Native PC Renderer · Fused Character Network · Incremental Shader Cache · PS5 Pro DualSense · 54 Xbox Achievements · Private RP Studio</b></p>

  <p>
    <a href="https://github.com/rayray1244/MOONSHINE-/releases/latest">
      <img src="https://img.shields.io/github/v/release/rayray1244/MOONSHINE-?style=for-the-badge&color=F5C451&labelColor=11131A&label=RELEASE" alt="Latest Release" />
    </a>
    <a href="https://github.com/rayray1244/MOONSHINE-/releases/latest">
      <img src="https://img.shields.io/github/downloads/rayray1244/MOONSHINE-/total?style=for-the-badge&color=38BDF8&labelColor=11131A&label=DOWNLOADS" alt="Downloads" />
    </a>
    <img src="https://img.shields.io/badge/Platform-Windows%2010%2F11%20x64-A78BFA?style=for-the-badge&labelColor=11131A" alt="Windows x64" />
    <img src="https://img.shields.io/badge/Shaders-90%20SM%206.6%20Wave32-34D399?style=for-the-badge&labelColor=11131A" alt="90 SM 6.6 Shaders" />
    <a href="LICENSE">
      <img src="https://img.shields.io/badge/License-GPL--3.0-94A3B8?style=for-the-badge&labelColor=11131A" alt="GPL-3.0" />
    </a>
  </p>

  <p>
    <a href="https://github.com/rayray1244/MOONSHINE-/releases/latest"><b>Download Portable Release</b></a>
    &nbsp;·&nbsp;
    <a href="#english"><b>English</b></a>
    &nbsp;·&nbsp;
    <a href="#русский"><b>Русский</b></a>
    &nbsp;·&nbsp;
    <a href="#benchmarks"><b>4K Benchmarks</b></a>
    &nbsp;·&nbsp;
    <a href="#building-from-source"><b>Build</b></a>
  </p>
</div>

---

<a id="english"></a>

## English

**MOONSHINE** is a standalone, portable Windows x64 runtime, minimal launcher, and private RP platform engineered for **maximum native 4K GPU throughput, zero-stutter frame pacing, low VRAM footprint, fast incremental shader updates, full PS5 Pro DualSense immersion, and 0% visual downgrade** — no draw-distance cuts, no shadow stripping, no disk-bloating texture repacking, and no ray-tracing compromises.

### Core Highlights

| Pillar | What You Get |
|---|---|
| **Dual D3D12 Engine (Normal + Turbo Native)** | Switch in 1 click between the **Normal** renderer (`PlaneRing`, `RenderOpt`, `vram_trim`, `4 MiB` small-UAV `card_pool`, `KIND_04 0x1847` async rays) and the **Native PC** renderer (`hustler-pc`) featuring `ExecuteIndirect` Mesh MultiDraw, lock-free 4,096-slot Pinned Raw-View Cache, event-driven `SetEventOnCompletion` retirement, AVX2 streaming writes, 8-shard + L1 caches, O(1) Enhanced Barriers, `16×` AF, and `Beside 0x1847` Async Compute. |
| **Fused Character Network & VRAM Saver** | IEEE-754 FP16 Dekker-FMA lossless character-network fusion collapses **184 → 2** compute dispatches (`-74%` CPU pass recording) in both Normal and Native. Single-slot NGX SR/RR + immediate `slFreeResources` on FG off saves **450–950 MiB** (Native) / **1.0–1.9 GB** (Normal) VRAM with RR Preset E default, NVIDIA `auto` mip-bias sharpness curve, and auto full-rate opaque reflections. |
| **Incremental Shader Cache & Auto-Cleanup** | No more 30-minute rebuilds after updates. Native stays in a canonical `<root>/live/larp.exe` folder (keeping NVIDIA `DXCache`, AMD `DxcCache`, and Windows `D3DSCache` warm), hardlinks `render.pack` in **0.0s** on code-only updates, delta-rebuilds changed shaders via `--base-pack` in **~35s** (reusing 37,700+ unchanged programs), and auto-deletes obsolete multi-GB folders. Normal uses `warm-manifest-v3` selective invalidation. |
| **90 Promoted SM 6.6 Wave32 Shaders (181 HLSLs)** | Hand-tuned lossless SM 6.6 replacements compiled with `-enable-16bit-types` and `dxil.dll`-validated with **0 errors** across all 5 GPU profiles (`25,904` programs): world G-Buffer, prop foliage, vehicle liveries, pedestrians, nighttime volumetric spotlights, tiled PBR emissive/translucency, linear depth, crisp daytime/storm/nighttime volumetric clouds (`CS_Gather_Classified_{0,2,4,18}` + RTX 50 Blackwell `[branch]` guards), 9-bit wide-tile sun shadows, cascade shadows, sky, hair VBuffer, material tiles (`34 barriers → 1`, `448+ LDS atomics → 0`), and automatic RTX 50 OOM protection (`47 GB → 0.6 GB` peak RAM). |
| **Zero-Stutter Streaming, 8-Slot Audio & Achievements** | Per-frame `3 ms` mip-residency budget (`LARP_MIPS_FRAME_BUDGET_US`), 8-slot lock-free audio command ring (`LARP_AUDIO_RING_8`), optional startup Bink movie skip (`LARP_SKIP_INTRO=1`), `BVH Ultra+`, plus **54 Xbox-style Achievements (`1000G`)** with native 4K D3D12 slide-in toast, procedural Xbox chime, save-load anti-spam burst cap (`MAX_BURST_TOASTS=2`), automatic Windows Russian locale detection, and a clean **Trophies** page. |
| **PS5 Pro DualSense Suite & Minimal Launcher** | Full USB + Bluetooth DualSense (adaptive triggers `0–20` + `AlwaysOnStiffness`, 385-tap Kaiser-sinc HD audio-haptics, built-in speaker with 3.5 mm jack auto-mute, 6-axis IMU gyro aiming/steering, lightbar/LEDs/touchpad, live battery telemetry). Clean **Play · Settings · Saves** launcher, **Dark / Light** themes, **1-Click Auto-Optimize PC**, `SHA256SUMS.txt`-verified 1-click GitHub auto-updater, EcoQoS OFF + Hybrid P/E & Dual-CCD X3D scheduler, and built-in **RP Studio** (`moonshine-server.exe`). |

### What's New in v0.14.0

- **Wave-7 SM 6.6 Wave32 Promoted Pixel Shaders (`81 → 90` promoted, `181` active HLSLs, 100% lossless):** Profile-guided from 4K GPU `--card-times`, optimizing the 9 hottest remaining pixel shaders across both Normal and Native renderers (**-19.5%** direct shader GPU time, **-0.93 ms/frame** steady-state Graphics Queue on RTX 5070 4K with **0 visual regressions**):
  - **World & Foliage G-Buffer:** `7bdefdfd` (`PS_DeferredTextured`, **-21.9%** GPU time, `-38.9%` DXIL, `-37.1%` IR, `quadReadLaneAt 37→0`) and rebuilt `#2811`-compliant `64ea0f34` (`PS_PropFoliageGBuffer`, **-10.4%** GPU time, `-32.4%` DXIL, returned cleanly from retired).
  - **Nighttime Volumetrics & Tiled PBR:** `15c34c90` (`PSSpotLightAtmosphericVolumetric`, **-44.5%** GPU time, cookie sampling hoisted out of the 6-step raymarch loop, `t252` eliminated), `1702071f` (`TL_PS_NoDir_PBR_MATERIAL_TRANSLUCENCY`, **-32.9%** GPU time, `-28.6%` DXIL), and `612df297` (`TL_PS_NoDir_PBR_MATERIAL_EMISSIVE`, **-20.8%** GPU time, `-28.9%` DXIL).
  - **Linear Depth, Vehicles & Pedestrians:** `bff8660b` (`PS_LinearDepth`, **-10.2%** GPU time, wave-culled `ddx_coarse`/`ddy_coarse`), `4e1ca500` (`PS_LinearDepthOpaque`, `-17.6%` DXIL, drops wave ops), `4b3d2c8f` (`PS_VehicleLivery`, `-30.3%` DXIL, `-44.1%` raw loads), and `398971d1` (`PS_DeferredPedTexturedNC`, `-22.6%` DXIL, `-55.6%` raw loads, `t252` eliminated).
  - **31-Second Incremental Native Update:** `--base-pack` delta updates all 9 changed shaders & 85 pairs while reusing 37,755 unchanged programs (`37,977` total, 0 unserved registers).
- **Smart Xbox Achievements Polish (`54 Achievements / 1000G`):**
  - **Anti-Spam Save-Load Burst Cap:** Loading an existing save still records 100% of unlocked achievements in `achievements.json`, while coalescing the live toast queue to at most `2` highest-G / rarest banners instead of flooding the screen (opt-out via `LARP_ACHIEVEMENT_SYNC_QUIET=0`).
  - **Automatic Russian Locale Detection:** Fresh `achievements.json` files automatically detect Windows Russian UI locale (`GetUserDefaultUILanguage()` / `LARP_LOCALE`) so 4K achievement toasts appear in Russian out of the box on Russian Windows.
- **Verified `PGO + Fat-LTO + CGU=1 + x86-64-v3` Performance Gains:** Pure Native 4K Series X reaches **28.86 FPS** (`p50 34.34 ms`, sub-40 ms `p99 39.68 ms`, breaking **30.45 FPS** at night with NO DLSS/FSR/FG); 4K DLSS Perf + HW RT + RR reaches **40.85 FPS** (`p99 39.11 ms`, night **42.11 FPS**); Native PC 60s 4K flyover reaches **27.8 FPS** (`p50 33.7 ms`, night windows up to **30.8 FPS**).

<details>
<summary><b>Previous Releases (v0.13.0 · v0.12.0 · v0.11.1 · v0.11.0)</b></summary>

- **v0.13.0:** Fixed smeared daytime/nighttime volumetric clouds (`CS_Gather_Classified_2` class-stride + RTX 50 `[branch]` cloud-shadow guards), Ray Reconstruction VRAM Saver (`-1.0–1.9 GB` Normal / `-450–950 MiB` Native) + RR Preset E default + NVIDIA `auto` mip-bias + full-rate opaque reflections, Fused Character Network (`184 → 2` dispatches, IEEE-754 FP16 Dekker-FMA), Native Mesh MultiDraw + 4,096-slot Pinned Raw-View Cache, Normal `PlaneRing`/`RenderOpt`, surgical `KIND_04 0x1847` async rays + `P42` fix, age-tiered `vram_trim`, `3 ms` mip residency budget, 8-slot audio command ring, `BVH Ultra+` + 3 new quality settings, and optional `LARP_SKIP_INTRO=1`.
- **v0.12.0:** Fixed near sun shadows (9-bit wide-tile X packing across 21 shaders + bit-31 arena short-words), incremental Native `<root>/live/larp.exe` & `--base-pack` delta shader cache + auto-cleanup, Normal `warm-manifest-v3`, Turbo Native v2 (`pc-landed`, AVX2 streaming writes, L1/8-shard textures, O(1) barriers), Wave-6 SM 6.6 shaders (81 promoted / 172 HLSL), Windows EcoQoS OFF + Hybrid P/E & Dual-CCD X3D scheduler, and 54 Xbox-style Achievements (`1000G`).
- **v0.11.1:** Fixed Native `recorder.rs` arena short-word handling on `t252` replacements, retired faulty `7e39ed4b99383eeb.pixel`, added Native `SUN_TILES` & `NVIDIA_ALONE` guards, fixed locked-DLL auto-updates (`D3D12Core.dll`), migrated legacy themes to Dark/Light, and unified in-game overlay branding.
- **v0.11.0:** Full SM 6.6 shader-replace parity inside Native `render.pack` (`37,977` programs, 0 unserved registers), NVIDIA Blackwell OOM guard (`47 GB → 0.6 GB` peak RAM), zero-hitch `NtGetNextThread` enumeration, 64-entry L1 program cache + 8-shard `Programs`, `16×` AF static samplers, slim list barriers, and complete PS5 Pro DualSense USB+BT support.

</details>

<a id="benchmarks"></a>

### Verified 4K Benchmarks

> **Test Rig:** RTX 5070 12 GB · Ryzen 7 9800X3D · Native `3840×2160` · **100% Lossless** · Full Reflections **ON** · HW RT **ON** · Frame Generation **OFF** · VSync **OFF** (`VIrage 0.7.3` & Native 60s Day/Night Downtown Flyover, `0` panics, `0` errors).

| Scenario & Preset | Baseline | **MOONSHINE v0.14.0 (`PGO + Fat-LTO · x86-64-v3`)** | Gain |
|---|---:|---:|---:|
| **4K Series X DLSS Perf + HW RT + RR — Vice City Downtown** | 36.93 FPS | **40.85 FPS** (`p50 24.30 ms` · `p99 39.11 ms` · night `42.11 FPS`) | **+10.6% (`+6.4%` vs v0.10)** |
| **Pure Native 4K — Series X (NO DLSS / FSR / FG, Normal)** | 19.67 *(FSR Native)* / 21.58 FPS | **28.86 FPS** (`p50 34.34 ms` · `p99 39.68 ms` · night **`30.45 FPS`**) | **+46.7% (`+33.7%` vs no-FSR)** |
| **Pure Native 4K — Native PC (`hustler-pc`, NO DLSS / FSR / FG)** | 21.58 FPS | **27.8 FPS** 60s flyover (`p50 33.7 ms`, night windows **`30.8 FPS`**) | **+28.8% (60s flyover)** |
| **Pure Native 4K — PS5 Pro Max (All 59 Ultra Opts, NO DLSS/FG)** | 22.46 FPS | **24.71+ FPS** (`40.47 ms` · `p50 39.73 ms` · `1%L 20.49`) | **+10.0%+ (`-4.04 ms/frame`)** |

### Quick Start (Portable)

1. Download **`MOONSHINE-v0.14.0-Portable.zip`** from [Releases](https://github.com/rayray1244/MOONSHINE-/releases/latest) and extract to any clean folder.
2. **NVIDIA RTX 20/30/40/50:** Right-click `Apply-NVIDIA-Profile-Admin.bat` → **Run as Administrator** once.
3. Launch `moonshine-launcher.exe`, select your game folder (`game_scarlett_master.exe`), and click **Auto-Optimize PC** (plus **PS5 Pro DualSense (Max)** if using a DualSense controller).
4. Click **Play** — switch between **Normal** and **Native PC** renderer anytime in Settings, or press **F10** in-game for live tweaks.
5. Future updates install in 1 click directly inside the launcher (**Check for Updates**) without wiping saves, settings, or shader caches.

<a id="building-from-source"></a>

### Building from Source

Requires Windows 10/11 x64, Rust `1.98.1`, Node.js + Corepack (`pnpm`), and Windows SDK (`dxc.exe`).

```powershell
# 1. Core runtime + RP server (Fat-LTO + AVX2/FMA/BMI2)
$env:RUSTFLAGS = "-C target-cpu=x86-64-v3"
cargo build --release --locked -p larp -p moonshine-rp-server

# 2. MOONSHINE Launcher (Tauri)
cd launcher
corepack pnpm install --frozen-lockfile
corepack pnpm run build
cd src-tauri
cargo build --release --locked

# 3. Turbo Native PC Renderer (Fat-LTO + CGU=1 + x86-64-v3)
cd ../../native
cargo build --release --locked --target x86_64-pc-windows-msvc `
  -p hustler-game -p hustler-shadermaker -p hustler-packtool -p vodka-native
```

---

<a id="русский"></a>

## Русский

**MOONSHINE** — автономный портативный Direct3D 12 рантайм, минималистичный лаунчер и приватная RP-платформа для Windows x64, созданные ради **максимального FPS в нативном 4K, ровного фреймтайма без микрофризов, бережного расхода VRAM, быстрого инкрементального кэша шейдеров, полноценного DualSense с PS5 Pro и 0% потери качества графики** — без урезания дальности прорисовки, теней, LOD, лишней перепаковки текстур на десятки гигабайт и компромиссов по трассировке лучей.

### Главные возможности

| Направление | Что внутри |
|---|---|
| **Два D3D12-рендера (Обычный + Turbo Native)** | Переключение в 1 клик между **Обычным** (`PlaneRing`, `RenderOpt`, `vram_trim`, 4 МиБ `card_pool`, асинхронные лучи `KIND_04 0x1847`) и **Native ПК-рендером** (`hustler-pc`): пакетный `ExecuteIndirect` Mesh MultiDraw, lock-free кэш на 4 096 raw-вью, событийный `pc-landed`, AVX2 streaming writes, 8-шардовые + L1-кэши, O(1) барьеры, `16×` AF и Async Compute `Beside 0x1847`. |
| **Fused Character Network и экономия VRAM** | 100% точное (IEEE-754 FP16 Dekker-FMA) слияние нейросети персонажей сокращает **184 → 2** compute-вызова (`-74%` нагрузки CPU на проход) в обоих рендерах. Единый слот NGX SR/RR и мгновенное освобождение памяти при выключении FG экономят **450–950 МиБ** (Native) / **1.0–1.9 ГБ** (Обычный) VRAM, а пресет RR E по умолчанию, кривая резкости `auto` mip-bias для NVIDIA и полноразмерные отражения улучшают картинку без потерь. |
| **Инкрементальный кэш шейдеров и автоочистка диска** | Больше никаких 30-минутных пересборок после патчей. Native живёт в постоянной папке `<root>/live/larp.exe` (кэш NVIDIA `DXCache` / AMD `DxcCache` / Windows `D3DSCache` сохраняется!), переиспользует `render.pack` за **0.0 с** через hardlink при обновлениях кода, пересобирает только изменённые шейдеры через `--base-pack` за **~35 с** (переиспользуя 37 700+ готовых программ) и сам удаляет старые папки. В Обычном работает `warm-manifest-v3`. |
| **90 SM 6.6 Wave32 шейдеров (181 активный HLSL)** | Оптимизированные 100% lossless-шейдеры (`-enable-16bit-types`, `0` ошибок `dxil.dll` на всех 5 профилях GPU / `25 904` программах): G-Buffer мира, листва, транспорт, пешеходы, ночной объёмный свет, тайловый PBR (эмиссия и полупрозрачность), линейная глубина, чистые дневные/грозовые/ночные облака (`CS_Gather_Classified_{0,2,4,18}` + `[branch]`-защита RTX 50 Blackwell), 9-битные ближние солнечные тени, каскадные тени, небо, волосы, material tiles (`34 барьера → 1`, `448+ LDS-атомиков → 0`) и защита RTX 50 от раздувания RAM (`47 ГБ → 0.6 ГБ`). |
| **Плавный стриминг, 8-слотовый звук и 54 Xbox-ачивки** | Бюджет стриминга мипов `3 мс/кадр` (`LARP_MIPS_FRAME_BUDGET_US`), 8-слотовый буфер аудио-команд (`LARP_AUDIO_RING_8`), опциональный пропуск интро-роликов (`LARP_SKIP_INTRO=1`), режим `BVH Ultra+`, а также **54 Xbox-достижения (`1000G`)** с фирменным 4K D3D12-тостом, процедурным звуком, защитой от спама тостов при загрузке сейва (`MAX_BURST_TOASTS=2`), авто-русским языком по локали Windows и вкладкой **Достижения** в лаунчере. |
| **Полный PS5 Pro DualSense и минималистичный лаунчер** | USB + Bluetooth DualSense (адаптивные триггеры `0–20` + `AlwaysOnStiffness`, HD аудио-хаптика 385-tap Kaiser-sinc DSP, встроенный динамик с автоприглушением при 3.5 мм гарнитуре, 6-осевой гироскоп, подсветка/LED/тачпад, батарея в F10). Чистый лаунчер (**Играть · Настройки · Сохранения**), **Чёрная / Белая** темы, **«Авто-настройка под ПК»**, 1-клик автообновление с проверкой `SHA256SUMS.txt`, EcoQoS OFF + планировщик Hybrid P/E и Dual-CCD X3D, встроенный **RP-сервер** (`moonshine-server.exe`). |

### Что нового в v0.14.0

- **Волна-7 SM 6.6 Wave32 пиксельных шейдеров (`81 → 90` промоученных, `181` активный HLSL, 100% без потери качества):** по 4K GPU-профилю `--card-times` оптимизированы 9 самых тяжёлых оставшихся пиксельных шейдеров сразу для Обычного и Native рендеров (**-19.5%** прямого GPU-времени по 9 шейдерам, **-0.93 мс/кадр** общей графической очереди на RTX 5070 4K при **0 визуальных регрессий**):
  - **G-Buffer мира и листвы:** `7bdefdfd` (`PS_DeferredTextured`, **-21.9%** GPU-времени, `-38.9%` DXIL, `-37.1%` IR, `quadReadLaneAt 37→0`) и пересобранный с `#2811` `64ea0f34` (`PS_PropFoliageGBuffer`, **-10.4%** GPU-времени, `-32.4%` DXIL, чисто возвращён из retired).
  - **Ночной объёмный свет и тайловый PBR:** `15c34c90` (`PSSpotLightAtmosphericVolumetric`, **-44.5%** GPU-времени, сэмплинг cookie вынесен из 6-шагового raymarch-цикла, убран `t252`), `1702071f` (`TL_PS_NoDir_PBR_MATERIAL_TRANSLUCENCY`, **-32.9%** GPU-времени, `-28.6%` DXIL) и `612df297` (`TL_PS_NoDir_PBR_MATERIAL_EMISSIVE`, **-20.8%** GPU-времени, `-28.9%` DXIL).
  - **Линейная глубина, транспорт и пешеходы:** `bff8660b` (`PS_LinearDepth`, **-10.2%** GPU-времени, wave-cull + `ddx_coarse`/`ddy_coarse`), `4e1ca500` (`PS_LinearDepthOpaque`, `-17.6%` DXIL, убраны wave-операции), `4b3d2c8f` (`PS_VehicleLivery`, `-30.3%` DXIL, `-44.1%` raw loads) и `398971d1` (`PS_DeferredPedTexturedNC`, `-22.6%` DXIL, `-55.6%` raw loads, убран `t252`).
  - **Инкрементальное обновление Native за 31 секунду:** дельта `--base-pack` обновляет ровно 9 шейдеров и 85 пар, переиспользуя 37 755 готовых программ (`37 977` всего, 0 ошибок).
- **Умные Xbox-достижения (`54 ачивки / 1000G`):**
  - **Защита от спама при загрузке старого сохранения:** все 100% открытых достижений записываются в `achievements.json`, а на экран выводится максимум `2` самых редких/дорогих тоста вместо лавины баннеров (отключается через `LARP_ACHIEVEMENT_SYNC_QUIET=0`).
  - **Автоматический русский язык тостов:** при создании нового `achievements.json` определяется локаль Windows (`GetUserDefaultUILanguage()` / `LARP_LOCALE`) — на русской Windows 4K-тосты сразу идут на русском.
- **Проверенный прирост в сборке `PGO + Fat-LTO + CGU=1 + x86-64-v3`:** Чистый Натив 4K Series X вырос до **28.86 FPS** (`p50 34.34 мс`, `p99 39.68 мс` ниже 40 мс, ночью пробито **30.45 FPS** без DLSS/FSR/FG); 4K DLSS Perf + HW RT + RR вырос до **40.85 FPS** (`p99 39.11 мс`, ночью **42.11 FPS**); Native ПК 60-сек 4K-пролёт вырос до **27.8 FPS** (`p50 33.7 мс`, ночные окна до **30.8 FPS**).

<details>
<summary><b>Прошлые релизы (v0.13.0 · v0.12.0 · v0.11.1 · v0.11.0)</b></summary>

- **v0.13.0:** Полный фикс облаков и неба (`CS_Gather_Classified_2` class-stride + `[branch]`-защита RTX 50), экономия VRAM с Ray Reconstruction (`-1.0–1.9 ГБ` Обычный / `-450–950 МиБ` Native) + пресет RR E по умолчанию + кривая резкости `auto` mip-bias + полноразмерные отражения, Fused Character Network (`184 → 2` вызова, IEEE-754 FP16 Dekker-FMA), Native Mesh MultiDraw + Pinned Raw-View Cache, Normal `PlaneRing`/`RenderOpt`, хирургические асинхронные лучи `KIND_04 0x1847` + `P42`, возрастной `vram_trim`, бюджет мипов `3 мс`, 8-слотовое аудио, `BVH Ultra+` + 3 новые настройки и опциональный `LARP_SKIP_INTRO=1`.
- **v0.12.0:** Полный фикс ближних солнечных теней (9-битная упаковка тайлов в 21 шейдере + bit-31 arena short-words), инкрементальный кэш `<root>/live/larp.exe` и дельта `--base-pack` + автоочистка старых папок, Normal `warm-manifest-v3`, Turbo Native v2, Волна-6 SM 6.6 шейдеров (81 promoted / 172 HLSL), Windows EcoQoS OFF + Hybrid P/E и Dual-CCD X3D, и 54 Xbox-достижения (`1000G`).
- **v0.11.1:** Исправление arena short-words в Native `recorder.rs` для `t252`-замен, блокировка дефектного `7e39ed4b99383eeb.pixel`, защиты `SUN_TILES` и `NVIDIA_ALONE`, фикс автообновления занятых DLL (`D3D12Core.dll`), авто-миграция старых тем в Чёрную/Белую и единый брендинг оверлея.
- **v0.11.0:** Полный паритет SM 6.6 шейдер-замен в Native `render.pack` (`37 977` программ), защита NVIDIA Blackwell от OOM (`47 ГБ → 0.6 ГБ` RAM), `NtGetNextThread`, L1-кэш программ + 8-шардовый `Programs`, `16×` AF, облегчённые барьеры и полный PS5 Pro DualSense (USB + BT).

</details>

### Проверенные замеры в 4K

> **Стенд:** RTX 5070 12 ГБ · Ryzen 7 9800X3D · Натив `3840×2160` · **100% lossless** · Полные отражения **ВКЛ** · HW RT **ВКЛ** · Генерация кадров **ВЫКЛ** · VSync **ВЫКЛ** (`VIrage 0.7.3` и 60-сек пролёт Native Downtown день/ночь, `0` паник, `0` ошибок).

| Сценарий и пресет | База | **MOONSHINE v0.14.0 (`PGO + Fat-LTO · x86-64-v3`)** | Прирост |
|---|---:|---:|---:|
| **4K Series X DLSS Perf + HW RT + RR — Vice City Downtown** | 36.93 FPS | **40.85 FPS** (`p50 24.30 мс` · `p99 39.11 мс` · ночь `42.11 FPS`) | **+10.6% (`+6.4%` к v0.10)** |
| **Чистый Натив 4K — Series X (БЕЗ DLSS / FSR / FG, Обычный)** | 19.67 *(FSR Native)* / 21.58 FPS | **28.86 FPS** (`p50 34.34 мс` · `p99 39.68 мс` · ночь **`30.45 FPS`**) | **+46.7% (`+33.7%` к без-FSR)** |
| **Чистый Натив 4K — Native ПК (`hustler-pc`, БЕЗ DLSS / FSR / FG)** | 21.58 FPS | **27.8 FPS** 60-сек пролёт (`p50 33.7 мс`, ночные окна **`30.8 FPS`**) | **+28.8% (60-сек пролёт)** |
| **Чистый Натив 4K — Макс. PS5 Pro (все 59 Ultra-опций, БЕЗ DLSS/FG)** | 22.46 FPS | **24.71+ FPS** (`40.47 мс` · `p50 39.73 мс` · `1%L 20.49`) | **+10.0%+ (`-4.04 мс/кадр`)** |

### Быстрый старт (Portable)

1. Скачай **`MOONSHINE-v0.14.0-Portable.zip`** из [Releases](https://github.com/rayray1244/MOONSHINE-/releases/latest) и распакуй в любую чистую папку.
2. **NVIDIA (RTX 20/30/40/50):** один раз запусти `Apply-NVIDIA-Profile-Admin.bat` от имени администратора.
3. Открой `moonshine-launcher.exe`, укажи папку с игрой (`game_scarlett_master.exe`) и нажми **«Авто-настройка под ПК»** (и **«PS5 Pro DualSense (Макс)»**, если играешь на DualSense).
4. Нажми **«Играть»** — переключаться между **Обычным** и **Native ПК-рендером** можно в любой момент в Настройках, а **F10** открывает живые настройки прямо в игре.
5. Все последующие версии ставятся в 1 клик прямо из лаунчера (**«Проверить обновления»**) с сохранением сейвов, настроек и кэша шейдеров.

---

<div align="center">
  <sub>Licensed under <a href="LICENSE">GPL-3.0-or-later</a> · See <a href="ATTRIBUTION.md">ATTRIBUTION.md</a> and <a href="native/NOTICE.md">native/NOTICE.md</a> for full license notices.</sub>
</div>
