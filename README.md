<div align="center">
  <img src="launcher/public/brand/icon.svg" alt="MOONSHINE" width="96" height="96" />
  <h1>MOONSHINE</h1>
  <p><b>100% Lossless Native 4K Performance, Turbo Native PC Renderer, Full PS5 Pro DualSense Suite &amp; Private RP Platform for GTA VI</b></p>
  <p>
    <a href="#english"><b>English</b></a> · <a href="#русский"><b>Русский</b></a>
  </p>
  <p>
    <code>Fat-LTO + AVX2/FMA/BMI2 (x86-64-v3)</code> ·
    <code>81 Promoted SM 6.6 Wave32 Shaders</code> ·
    <code>172 Active HLSL Replacements</code> ·
    <code>Incremental Shader Cache</code> ·
    <code>54 Xbox Achievements</code> ·
    <code>PS5 Pro DualSense (USB + BT)</code> ·
    <code>Normal + Turbo Native D3D12</code> ·
    <code>0% Visual Downgrade</code>
  </p>
</div>

---

<a id="english"></a>

## English

**MOONSHINE** is an open-source, standalone GTA VI PC runtime, launcher, and private RP platform focused on **maximum Native 4K GPU throughput, zero-stutter frame pacing, Turbo Native PC Renderer performance, and full PS5 Pro DualSense immersion with 0% visual downgrade** (no draw-distance cuts, no shadow/LOD stripping, no RT/reflection compromises).

### What's New in MOONSHINE v0.12.0

- **Critical Near Sun Shadows Fix (Normal & Native)**
  - Fixed 9-bit wide-tile X packing across **21 shadow & tile shaders** (including the tiled sun-shadow writer `b8f3f7979d6bbc50`) plus bit-31 arena short-word checks in 4 `t252` shaders (`191ecaed`, `b8f3f797`, `926c46ba`, `13698681`), restoring crisp, accurate near shadows under characters, vehicles, and buildings across both renderers.
- **Incremental Shader & PSO Cache + Auto-Cleanup (No More 30-Minute Rebuilds)**
  - **Native**: Canonical `<root>/live/larp.exe` path with atomic staging/rollback preserves NVIDIA `DXCache`, AMD `DxcCache`, and Windows `D3DSCache` across updates; split `pack_key`/`full_key` reuses `render.pack` in **0.0s** via hardlink on runtime-only updates; delta `--base-pack` + `render.pack.meta` retranslates only changed shaders; obsolete `<32-hex>` cache folders are cleaned up automatically.
  - **Normal**: `warm-manifest-v3` (`VICMAN03`) with per-shader selective invalidation, path-independent identity, and union-merged `WarmedPipelines`.
- **Native PC Renderer (`hustler-pc`) Deep CPU/GPU Optimization**
  - Event-driven `pc-landed` (`SetEventOnCompletion` eliminating 1 ms polling), lock-free 64 KiB page bitmap, AVX2 streaming writes (`_mm256_stream_si256`), frame-scoped transient buffer cache, 8-shard + 64-entry L1 `Textures` cache, O(1) barrier layout tracking, background `files_card` copy coalescing, and single-lookup `Views::buffer()`.
- **Wave-6 SM 6.6 Wave32 Shaders (+9 New → 81 Promoted Shaders / 172 Active HLSLs)**
  - `bad01f53` (`CS_MaterialTilesInitial`: 34 barriers → **1**, 448+ LDS atomics → **0** via wave shuffles), `348e1e8c` (`CS_SkyMain`), `db875f50` + `3084ebdc` (cascade shadows), `2d0cace6` (hair VBuffer), `456f02b5` (composite blend), and 3 heavy World G-Buffer pixel shaders (`3711fdad`, `43e24028`, `47ec4323`). 100% lossless and visually verified in native 4K on RTX 5070.
- **Windows Anti-Throttling (EcoQoS OFF + Hybrid P/E & Dual-CCD X3D Scheduler) + Native PGO Support**
  - Disables Windows EcoQoS and routes background disk, PSO compile, and audio threads onto E-cores or the secondary CCD (leaving single-CCD X3D CPUs untouched), plus built-in 30s LLVM PGO counter flushing (`pgo_flush`) for Native `hustler_game.dll` alongside Fat-LTO + CGU=1 + `x86-64-v3` release builds.
- **Xbox-Style Achievements (54 GTA VI Trophies / 1000G)**
  - Offline runtime hooks in both Normal & Native (`achievements.json`), native D3D12 slide-in toast with procedural Xbox chime (golden shimmer for 50G+ rare achievements), and a clean **Trophies** page in the launcher (trophy icon in the top toolbar).

### What's New in MOONSHINE v0.11.1 (Hotfix)

- **Critical Native PC Renderer World Lighting, Shadows & GI Fix (`hustler-pc`)**
  - Fixed `recorder.rs` `all_slot_tables` stripping arena short-words (`HEAP_VIEW_SLOT`) on `t252` replacement shaders, which caused `ByteAddressBuffer` CBV reads in sun-shadow (`eae3498e`), RT GI probe, and reflection shaders to return `0` (resulting in pitch-black roads, buildings, and vehicles while characters remained lit). Restores 100% crisp sunlit asphalt, rain-wet night streets, full GI, and zero-copy ready-table binding.
  - **Retired Broken `7e39ed4b99383eeb.pixel.hlsl`** (`84` float-to-uint G-buffer albedo truncations causing black sparkly asphalt / dark wet surfaces) in both Normal and Native renderers (`72` promoted SM 6.6 Wave32 shaders · `163` active HLSL replacements · `509` clean release files).
  - **Native `SUN_TILES` (`2f03a2df`, `9991e29f`) & `NVIDIA_ALONE` (`57724872`) Guards**: prevents 16×16 dark sun-tile artifacts and refreshes Native `render.pack` automatically via the `sun-heap` pack tag.
- **Launcher Auto-Updater, Theme & Overlay Fixes**
  - **Locked-DLL Auto-Update Fix (`D3D12Core.dll: os error 5`)**: skips unchanged runtime DLLs and stages locked files via atomic rename so 1-click GitHub Releases updates always succeed cleanly.
  - **Legacy Purple-Theme Migration**: automatically migrates older purple theme configs to clean **Dark** or **Light** themes.
  - **Full `MOONSHINE 0.11.1` In-Game Overlay Rebrand**: F2 / F10 overlays now display `MOONSHINE 0.11.1` with the crescent moon emblem across both Normal and Native renderers.

### What's New in MOONSHINE v0.11.0

- **73 Promoted SM 6.6 Wave32 Shaders + 164 Active HLSL Replacements (513 Clean Release Files)**
  - Combines MOONSHINE's exclusive Wave 1–5 promoted shaders (`1cd9bc63`, `2f03a2df`, `ab5455fc`, `8bbcbda6`, `63381c32`, `c94c4c7b`, `48e74d16`, `71883e40`, `7168dd78`, `57724872`, `982f3ccc`, `5cf00dc3`, `6697dff1`, `c7feccae`, `6318f669`, `df11dcd0`, `d4f7cbbb`, `6d7fe774`, `2dc364df`, `f0c91b4d`, etc.) with 49 additional non-retired SM 6.6 promoted shaders from upstream/community ([ATTRIBUTION.md](ATTRIBUTION.md)), compiled with `-enable-16bit-types` and `dxil.dll`-validated with **0 errors**.
  - **Critical NVIDIA Blackwell (`616.00–620.99`, RTX 5070 / 5070 Ti / 5080 / 5090) OOM Guard**: automatically guards `be6ce5d849d51127` and `922e1d0ee1e19a85` on affected Blackwell drivers in **both Normal and Native PC renderers** — preventing a `50+ GB` `ptxas` system-memory explosion (`47 GB → 0.6 GB` peak private RAM verified on RTX 5070 `616.92`) while keeping our compact structured `ab5455fc` active and preserving all 73 promoted shaders on RTX 40/30, AMD, and Blackwell `621+`.
  - Includes RTX 50 cloud-shadow bounds guard and 5-profile deterministic shader manifest (`nvidia`, `amd`, `amd-rdna2`, `amd-rdna4`, `amd-wine` — **0 errors** across `25,904` programs).
- **Turbo Native PC Renderer (`native/`) — Full Shader-Replace Parity + Stutter Elimination**
  - **100% Shader-Replace Parity in Native (`render.pack`)**: `shadermaker.exe` & `hustler-pc` now embed and bind all promoted SM 6.6 shaders (`EVERY_ENTRY -> all_slot_tables`, `RT_COUNTS` `u252`, `.cbvs/.srvs/.tsrvs/.tuavs/.views/.interface`) — verified offline across all **37,977 programs** (`0` unserved registers, `0` unknown samplers).
  - **Zero-Hitch Thread Enumeration (`NtGetNextThread`)**: replaces `CreateToolhelp32Snapshot` stalls (`140–340 ms` spikes every 5 seconds) across both Normal and Native renderers.
  - **64-Entry Per-Recorder L1 Program Cache + 8-Shard `Programs::by_object`**: eliminates cross-core lock and `Arc` refcount contention on hot shader switches in Native PC Renderer.
  - **16× Anisotropic Filtering on Native Static Samplers** (`WIDE` sampler table, baked into root signature).
  - **Native Memory & Barrier Turbo**: 2 GiB frame-data arena boundary splitting (`split_window_runs`), severe-fragmentation file-texture heap compaction (`256 MiB` threshold), slim list barriers (`LARP_PC_SLIM_LIST_BARRIERS` with UAV-safe scoping), `Beside 0x1843` Async Compute (`workers=5`), RTAS idle scratch trim, `90`-frame idle texture reclaim, configurable `LARP_SWAP_BUFFERS` (`2..=4`, default `3`), and Blackwell `DXCache\*.nvph` wipe fix.
- **Full PS5 Pro DualSense Suite on PC (USB + Bluetooth, Normal + Native + Launcher)**
  - **Adaptive Triggers** (`0–20` boost + `AlwaysOnStiffness`), **HD Audio-Haptics** (385-tap Kaiser-sinc DSP, BT `0x32` HD haptics, `engine_haptics`, USB audio-haptics fix in Native), **Built-in Controller Speaker** (with 3.5 mm jack auto-mute), **6-Axis IMU Gyro Aiming & Vehicle Steering**, **Lightbar / Player LEDs / Touchpad Split**, **live F10 battery telemetry**, and **1-Click "PS5 Pro DualSense (Max)" preset** in Simple Settings (14 languages).
- **MOONSHINE RP Studio & Minimal Portable Launcher**
  - Clean 3-tab launcher (**Play · Settings · Saves**), **Dark / Light** themes, **1-Click Auto-Optimize PC**, **GitHub Releases Auto-Updater** (`SHA256SUMS.txt` verified), and built-in **FiveM-style RP Studio** (`moonshine-server.exe`, 20 Hz UDP sync, SHA-256 mod auto-sync, tucked cleanly under the top-bar globe icon and dormant in single-player).

### Verified Benchmarks (RTX 5070 12 GB + Ryzen 7 9800X3D · 100% Lossless · Frame Gen OFF · VSync OFF)

> **VIrage 0.7.3 (4K `3840×2160`):** Verified baseline & v0.10.0 runs (`reason="verified table"`, `0` refused replacements, `0` dropped draws). Full v0.11.0 Normal & Turbo Native A/B battle numbers are being captured and will be appended right after.

| Benchmark & Preset | Baseline / v0.9 | **MOONSHINE v0.10.0 (Fat-LTO)** | Gain |
|---|---:|---:|---:|
| **Pure Native 4K — Series X (NO DLSS, NO FSR, NO FG)** | 19.67 FPS *(v0.9 FSR Native)* / 21.58 FPS *(no FSR)* | **27.58 FPS** (`36.25 ms`, `1%L 23.78`, `0.1%L 22.55`, `max 44.35 ms`, `0` ≥50 ms) | **+40.2% vs v0.9 FSR Native (+27.8% vs no-FSR)** |
| **Pure Native 4K — True `PS5 Pro` Max (All 59 Ultra opts, VRS OFF, NO DLSS/FG)** | 22.46 FPS *(Wave 1)* | **24.71 FPS** (`40.47 ms`, `p50 39.73 ms`, `1%L 20.49`, `0.1%L 18.24`, `max 54.83 ms`) | **+10.0% over W1 (`-4.04 ms/frame`, sub-40 ms median)** |
| **4K Series X DLSS Perf — Vice City Downtown (HW RT + RR + Reflex)** | 36.93 *(Base)* / 37.31 FPS *(v0.9)* | **38.39 FPS** (`0.1%L 24.17`, `max 41.39 ms`, `0` hitches ≥50 ms) | **+4.0% vs Base (+2.9% vs v0.9)** |
| **4K Series X DLSS Perf — Fast Drive Streaming (HW RT + RR + Reflex)** | 34.00 *(Base)* / 33.65 FPS *(v0.9)* | **36.44 FPS** (`p50 27.21 ms`, `1%L 21.24`, `0.1%L 17.43`, ≥50 ms `24→11`) | **+8.3% vs v0.9 (`-2.28 ms/frame`, -54% hitches)** |

### Quick Start (Portable)

1. **NVIDIA RTX 20/30/40/50:** Run `Apply-NVIDIA-Profile-Admin.bat` once as Administrator.
2. Launch `moonshine-launcher.exe` and select your GTA VI folder (`game_scarlett_master.exe`).
3. Click **Auto-Optimize PC** once (and **PS5 Pro DualSense (Max)** if using a DualSense controller over USB or Bluetooth).
4. Click **Play** (switch between **Normal** and **Native PC** renderer anytime in Simple Settings; if upgrading to v0.11.0 with Native PC Renderer, let Native prepare once so all promoted SM 6.6 shaders bake into your `render.pack`).
5. Run `Collect-Perf-Report.bat` anytime to generate a privacy-redacted FPS/VRAM telemetry archive.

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

# 3. Optimized Native Renderer (Fat-LTO + CGU=1 + x86-64-v3)
cd ../../native
cargo build --release --locked --target x86_64-pc-windows-msvc `
  -p hustler-game -p hustler-shadermaker -p hustler-packtool -p vodka-native
```

---

<a id="русский"></a>

## Русский

**MOONSHINE** — открытый автономный рантайм, лаунчер и RP-платформа для GTA VI на ПК с акцентом на **максимальную скорость в нативном 4K, ускоренный Native ПК-рендер, идеальную плавность без микрофризов и полную поддержку DualSense с PS5 Pro без потери графики** (100% lossless — без обрезки дальности, теней, LOD, отражений и RT).

### Что нового в MOONSHINE v0.12.0

- **Критическое исправление ближних солнечных теней (Обычный и Native)**
  - Исправлена 9-битная упаковка тайлов в **21 шейдере** (включая генератор солнечных тайлов `b8f3f7979d6bbc50`) и проверка bit-31 arena short-words в 4 `t252`-шейдерах (`191ecaed`, `b8f3f797`, `926c46ba`, `13698681`) — ближние тени под персонажами, машинами и зданиями снова кристально чёткие в обоих рендерах.
- **Инкрементальный кэш шейдеров и автоочистка старых папок (Больше никаких 30-минутных пересборок)**
  - **Native**: Постоянный путь `<root>/live/larp.exe` с атомарным обновлением и откатом сохраняет кэш NVIDIA `DXCache`, AMD `DxcCache` и Windows `D3DSCache` между версиями; при обновлениях без смены шейдеров `render.pack` переиспользуется за **0.0 с** через hardlink; при изменении шейдеров работает дельта-сборка `--base-pack` + `render.pack.meta`; старые многогигабайтные `<32-hex>` папки удаляются автоматически.
  - **Обычный**: Манифест `warm-manifest-v3` с точечной инвалидацией только изменённых шейдеров без сброса всего кэша.
- **Глубокое ускорение Native ПК-рендера (`hustler-pc`)**
  - Событийный `pc-landed` (`SetEventOnCompletion` вместо 1 мс пуллинга), lock-free 64 KiB bitmap страниц, AVX2 streaming writes (`_mm256_stream_si256`), кэш временных буферов кадра, 8-шардовый + L1-кэш текстур, O(1) учёт барьеров, слияние copy-списков в `files_card` и 1-lookup `Views::buffer()`.
- **Волна 6 SM 6.6 Wave32 шейдеров (+9 новых → 81 promoted шейдер / 172 активных HLSL)**
  - `bad01f53` (`CS_MaterialTilesInitial`: 34 барьера → **1**, 448+ LDS-атомиков → **0** через wave-инструкции), `348e1e8c` (небо), `db875f50` + `3084ebdc` (каскадные тени), `2d0cace6` (волосы), `456f02b5` (композит) и 3 тяжёлых World G-Buffer пиксельных шейдера (`3711fdad`, `43e24028`, `47ec4323`). 100% lossless, проверено в нативном 4K на RTX 5070.
- **Анти-троттлинг Windows (EcoQoS OFF + Hybrid P/E и Dual-CCD X3D) + поддержка Native PGO**
  - Отключение Windows EcoQoS и умная раскладка фоновых потоков (чтение, компиляция PSO, звук) на E-ядра или второй CCD (не мешая одночиплетным X3D), плюс встроенный 30-секундный сброс счётчиков LLVM PGO (`pgo_flush`) в Native `hustler_game.dll` и релизная сборка `Fat-LTO + CGU=1 + x86-64-v3`.
- **Xbox-ачивки GTA VI (54 достижения / 1000G)**
  - Офлайн-перехват всех 54 достижений в Обычном и Native рендерах (`achievements.json`), нативный D3D12-тост с фирменным звуком (золотое свечение для редких 50G+) и страница «Достижения» в лаунчере (иконка кубка в верхней панели).

### Что нового в MOONSHINE v0.11.1 (Хотфикс)

- **Критическое исправление освещения мира, теней и GI в Native ПК-рендере (`hustler-pc`)**
  - Исправлен баг в `recorder.rs` (`all_slot_tables`), который сбрасывал arena short-words (`HEAP_VIEW_SLOT`) у `t252`-замен, из-за чего шейдеры солнечных теней (`eae3498e`), RT GI-зондов и отражений читали нули из CBV-буферов (мир, дороги и машины становились полностью чёрными при освещённых персонажах). Полностью возвращены чёткий дневной асфальт, мокрые ночные улицы, GI, тени и zero-copy таблицы дескрипторов.
  - **Выпилен сломанный шейдер `7e39ed4b99383eeb.pixel.hlsl`** (`84` ошибочных усечения `float → uint` в G-буфере альбедо, дававших чёрный асфальт и тёмные мокрые поверхности) с авто-блокировкой в Обычном и Native рендерах (`72` promoted SM 6.6 Wave32 шейдера · `163` активных HLSL-замены · `509` чистых файлов).
  - **Защита `SUN_TILES` (`2f03a2df`, `9991e29f`) и `NVIDIA_ALONE` (`57724872`) в Native**: исключает тёмные квадраты 16×16 на солнечном свете и автоматически обновляет `render.pack` через тег `sun-heap`.
- **Исправления автообновления, тем и оверлея**
  - **Фикс автообновления (`D3D12Core.dll: os error 5`)**: неизменённые DLL пропускаются, а занятые обновляются через безопасное переименование — обновления в 1 клик с GitHub больше не падают.
  - **Авто-миграция старой фиолетовой темы** из прошлых конфигов в чистую **Чёрную** или **Белую** тему.
  - **Полный ребрендинг игрового оверлея (F2 / F10)**: теперь отображается `MOONSHINE 0.11.1` со значком полумесяца в обоих рендерах.

### Что нового в MOONSHINE v0.11.0

- **73 нативных promoted SM 6.6 Wave32 шейдера + 164 активных HLSL-замены (513 чистых файлов)**
  - Объединяет все эксклюзивные оптимизации MOONSHINE (Волны 1–5: `1cd9bc63`, `2f03a2df`, `ab5455fc`, `8bbcbda6`, `63381c32`, `c94c4c7b`, `48e74d16`, `71883e40`, `7168dd78`, `57724872`, `982f3ccc`, `5cf00dc3`, `6697dff1`, `c7feccae`, `6318f669`, `df11dcd0`, `d4f7cbbb`, `6d7fe774`, `2dc364df`, `f0c91b4d` и др.) и 49 дополнительных актуальных SM 6.6 шейдеров сообщества ([ATTRIBUTION.md](ATTRIBUTION.md)), собранных с `-enable-16bit-types` и проверенных `dxil.dll` с **0 ошибок**.
  - **Критическая защита от OOM на NVIDIA Blackwell (`616.00–620.99`, RTX 5070 / 5070 Ti / 5080 / 5090)**: в **обоих** рендерах (Обычном и Native) добавлена авто-защита от бага `ptxas` на `be6ce5d849d51127` и `922e1d0ee1e19a85` — пиковое потребление RAM при компиляции снижено с **47+ ГБ до 0,6 ГБ** (проверено на RTX 5070 `616.92`), при этом наш компактный `ab5455fc` остаётся активным, а на RTX 40/30, AMD и драйверах `621+` работают все 73 шейдера.
  - Включена защита от артефактов облачных теней на RTX 50 и детерминированный 5-профильный манифест (`nvidia`, `amd`, `amd-rdna2`, `amd-rdna4`, `amd-wine` — **0 ошибок** на `25 904` программах).
- **Ускоренный Native ПК-рендер (`native/`) — полный паритет шейдер-замен и ликвидация фризов**
  - **100% поддержка всех 164 HLSL-замен прямо в `render.pack`**: `shadermaker.exe` и `hustler-pc` теперь вшивают и биндят все promoted SM 6.6 шейдеры (`EVERY_ENTRY -> all_slot_tables`, `RT_COUNTS` `u252`, `.cbvs/.srvs/.tsrvs/.tuavs/.views/.interface`) — проверено на всех **37 977 программах** игры (`0` необслуженных регистров, `0` неизвестных сэмплеров).
  - **Устранение 5-секундных статтеров (`NtGetNextThread`)**: замена тяжёлого `CreateToolhelp32Snapshot` (срезает микрофризы `140–340 мс` раз в 5 секунд) в обоих рендерах.
  - **64-слотовый L1-кэш программ на рекордер + 8-шардовый `Programs::by_object`**: убирает блокировки и борьбу ядер CPU за счётчики ссылок `Arc` при переключении шейдеров в Native.
  - **16× анизотропная фильтрация в Native** (на статических сэмплерах `WIDE`, без потери резкости дорог и текстур).
  - **Оптимизации памяти и барьеров Native**: безопасное разбиение 2 ГБ frame-арены (`split_window_runs`), дефрагментация текстурной кучи при фрагментации >256 МБ, облегчённые барьеры командных списков (`LARP_PC_SLIM_LIST_BARRIERS` с защитой UAV), Async Compute `Beside 0x1843` (`workers=5`), очистка idle RTAS и текстур (90 кадров), настраиваемый `LARP_SWAP_BUFFERS` (`2..=4`, по умолчанию `3`) и фикс сброса кэша `NVIDIA\DXCache\*.nvph` на RTX 50.
- **Полный набор фишек DualSense с PS5 Pro на ПК (USB + Bluetooth, Обычный + Native + Лаунчер)**
  - **Адаптивные триггеры** (усиление `0–20` + `AlwaysOnStiffness`), **HD аудио-хаптика** (385-таповый Kaiser-sinc DSP, Bluetooth `0x32`, `engine_haptics`, фикс USB аудио-хаптики в Native), **встроенный динамик геймпада** (с автоприглушением при подключении 3.5 мм гарнитуры), **6-осевой гироскоп (IMU)** для прицеливания и руления, **подсветка / LED / разделённый тачпад**, **индикатор батареи в F10** и кнопка **«PS5 Pro DualSense (Макс)»** в 1 клик (14 языков).
- **MOONSHINE RP и минималистичный портативный лаунчер**
  - Чистое меню (**Играть · Настройки · Сохранения**), 2 темы (**Чёрная / Белая**), **«Авто-настройка под ПК»**, **автообновление с GitHub Releases** по `SHA256SUMS.txt` и встроенная **1-Click RP Server & Modding Studio** (`moonshine-server.exe`, под иконкой глобуса, в одиночной игре полностью спит).

### Проверенные замеры (RTX 5070 12 ГБ + Ryzen 7 9800X3D · 100% lossless · FG ВЫКЛ · VSync ВЫКЛ)

> **VIrage 0.7.3 (4K `3840×2160`):** проверенная база и v0.10.0 (`reason="verified table"`, `0` отклонённых замен, `0` пропущенных отрисовок). Полные A/B замеры v0.11.0 (Обычный + Turbo Native) будут добавлены в таблицу сразу после прогона.

| Тест и пресет | База / v0.9 | **MOONSHINE v0.10.0 (Fat-LTO)** | Прирост |
|---|---:|---:|---:|
| **Чистый Натив 4K — Series X (БЕЗ DLSS, БЕЗ FSR, БЕЗ FG)** | 19.67 FPS *(v0.9 FSR Native)* / 21.58 FPS *(без FSR)* | **27.58 FPS** (`36.25 мс`, `1%L 23.78`, `0.1%L 22.55`, `макс 44.35 мс`, `0` ≥50 мс) | **+40.2% к v0.9 FSR Native (+27.8% к без-FSR)** |
| **Чистый Натив 4K — Макс. `PS5 Pro` (все 59 опций Ultra, VRS OFF, БЕЗ DLSS/FG)** | 22.46 FPS *(Волна 1)* | **24.71 FPS** (`40.47 мс`, `p50 39.73 мс`, `1%L 20.49`, `0.1%L 18.24`, `макс 54.83 мс`) | **+10.0% к W1 (`-4.04 мс/кадр`, медиана <40 мс)** |
| **4K Series X DLSS Perf — Vice City Downtown (HW RT + RR + Reflex)** | 36.93 *(База)* / 37.31 FPS *(v0.9)* | **38.39 FPS** (`0.1%L 24.17`, `макс 41.39 мс`, `0` фризов ≥50 мс) | **+4.0% к базе (+2.9% к v0.9)** |
| **4K Series X DLSS Perf — Fast Drive (езда, HW RT + RR + Reflex)** | 34.00 *(База)* / 33.65 FPS *(v0.9)* | **36.44 FPS** (`p50 27.21 мс`, `1%L 21.24`, `0.1%L 17.43`, ≥50 мс `24→11`) | **+8.3% к v0.9 (`-2.28 мс/кадр`, -54% фризов)** |

### Быстрый старт (Portable)

1. На видеокартах **NVIDIA (RTX 20/30/40/50)** один раз запустите от имени администратора `Apply-NVIDIA-Profile-Admin.bat`.
2. Откройте `moonshine-launcher.exe` и укажите папку с GTA VI (`game_scarlett_master.exe`).
3. Нажмите **«Авто-настройка под ПК»** (и **«PS5 Pro DualSense (Макс)»**, если играете на DualSense по USB или Bluetooth).
4. Нажмите **«Играть»** (переключаться между **Обычным** и **Native ПК-рендером** можно в 1 клик в Настройках; при первом переходе на Native в v0.11.0 дайте ему 1 раз собрать обновлённый `render.pack` со всеми 73 шейдерами).
5. Для снятия чистой телеметрии запустите `Collect-Perf-Report.bat` — соберёт ZIP с FPS/VRAM без личных данных.

---

## License & Attribution

Licensed under **GPL-3.0-or-later** — see [LICENSE](LICENSE), [ATTRIBUTION.md](ATTRIBUTION.md), and [native/NOTICE.md](native/NOTICE.md).
