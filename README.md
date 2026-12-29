<div align="center">
  <img src="launcher/public/brand/icon.svg" alt="MOONSHINE" width="108" height="108" />
  <h1>MOONSHINE</h1>
  <p><b>100% Lossless 4K Direct3D 12 Runtime · Turbo Native PC Renderer · Incremental Shader Cache · PS5 Pro DualSense · 54 Xbox Achievements · Private RP Studio</b></p>

  <p>
    <a href="https://github.com/rayray1244/MOONSHINE-/releases/latest">
      <img src="https://img.shields.io/github/v/release/rayray1244/MOONSHINE-?style=for-the-badge&color=F5C451&labelColor=11131A&label=RELEASE" alt="Latest Release" />
    </a>
    <a href="https://github.com/rayray1244/MOONSHINE-/releases/latest">
      <img src="https://img.shields.io/github/downloads/rayray1244/MOONSHINE-/total?style=for-the-badge&color=38BDF8&labelColor=11131A&label=DOWNLOADS" alt="Downloads" />
    </a>
    <img src="https://img.shields.io/badge/Platform-Windows%2010%2F11%20x64-A78BFA?style=for-the-badge&labelColor=11131A" alt="Windows x64" />
    <img src="https://img.shields.io/badge/Shaders-81%20SM%206.6%20Wave32-34D399?style=for-the-badge&labelColor=11131A" alt="81 SM 6.6 Shaders" />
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

**MOONSHINE** is a standalone, portable Windows x64 runtime, minimal launcher, and private RP platform engineered for **maximum native 4K GPU throughput, zero-stutter frame pacing, fast incremental shader updates, full PS5 Pro DualSense immersion, and 0% visual downgrade** — no draw-distance cuts, no shadow stripping, and no ray-tracing compromises.

### Core Highlights

| Pillar | What You Get |
|---|---|
| **Dual D3D12 Engine (Normal + Turbo Native)** | Switch in 1 click between the rock-solid **Normal** renderer and the high-throughput **Native PC** renderer (`hustler-pc`) featuring event-driven `SetEventOnCompletion` fence retirement, AVX2 non-temporal writes (`_mm256_stream_si256`), 8-shard + L1 texture & program caches, O(1) Enhanced Barriers, `16×` anisotropic filtering, and `Beside 0x1843` Async Compute. |
| **Incremental Shader Cache & Auto-Cleanup** | No more 30-minute rebuilds after updates. Native stays in a canonical `<root>/live/larp.exe` folder (keeping NVIDIA `DXCache`, AMD `DxcCache`, and Windows `D3DSCache` warm), hardlinks `render.pack` in **0.0s** on code-only updates, performs `--base-pack` delta builds when shaders change, and automatically cleans up obsolete multi-GB folders. Normal uses `warm-manifest-v3` per-shader invalidation. |
| **81 Promoted SM 6.6 Wave32 Shaders (172 HLSLs)** | Hand-tuned lossless SM 6.6 replacements compiled with `-enable-16bit-types` and `dxil.dll`-validated with **0 errors** across all 5 GPU profiles (`25,904` programs): 9-bit wide-tile sun shadows, world G-Buffer pixels, cascade shadows, sky, hair VBuffer, material tiles (`34 barriers → 1`, `448+ LDS atomics → 0`), plus automatic NVIDIA RTX 50 (`616–620`) OOM protection (`47 GB → 0.6 GB` peak RAM). |
| **54 Xbox-Style Achievements (`1000G`)** | Full offline trophy tracking in both Normal and Native (`achievements.json`), native 4K D3D12 slide-in toast with procedural Xbox chime (golden shimmer for `50G+` rare unlocks), and a clean **Trophies** page tucked under the top-bar cup icon. |
| **PS5 Pro DualSense Suite (USB + Bluetooth)** | Adaptive triggers (`0–20` boost + `AlwaysOnStiffness`), 385-tap Kaiser-sinc HD audio-haptics (USB & BT `0x32`), built-in controller speaker (with 3.5 mm jack auto-mute), 6-axis IMU gyro aiming & vehicle steering, lightbar / player LEDs / touchpad split, live F10 battery telemetry, and a 1-click **PS5 Pro DualSense (Max)** preset. |
| **Minimal Launcher, Auto-Updater & RP Studio** | Distraction-free **Play · Settings · Saves** navigation, **Dark / Light** themes, **1-Click Auto-Optimize PC**, `SHA256SUMS.txt`-verified 1-click GitHub auto-updater, Windows EcoQoS disable + Hybrid P/E & Dual-CCD X3D scheduler, and built-in **RP Studio** (`moonshine-server.exe`, dormant in single-player). |

### What's New in v0.12.0

- **Near Sun Shadows Fixed (Normal & Native):** Fixed 9-bit wide-tile X packing across 21 shadow/tile shaders (including writer `b8f3f7979d6bbc50`) and bit-31 arena short-word handling in 4 `t252` shaders (`191ecaed`, `b8f3f797`, `926c46ba`, `13698681`), restoring crisp near shadows under characters, vehicles, and buildings in both renderers.
- **Incremental Shader & PSO Cache + Auto-Cleanup:** Canonical `<root>/live/larp.exe` with atomic rollback, **0.0s** hardlink `render.pack` reuse on code updates, `--base-pack` delta shader translation, automatic deletion of obsolete `<32-hex>` folders, and Normal `warm-manifest-v3` selective invalidation.
- **Turbo Native v2 (`hustler-pc`):** Event-driven `pc-landed`, lock-free 64 KiB page bitmap, AVX2 streaming writes, frame-scoped transient buffer cache, 8-shard + 64-entry L1 `Textures` cache, O(1) barrier layout tracking, `files_card` background copy coalescing, and single-lookup `Views::buffer()`.
- **Wave-6 SM 6.6 Wave32 Shaders (+9 New → 81 Promoted / 172 Active HLSLs):** `bad01f53` (34 barriers → **1**, 448+ LDS atomics → **0**), `348e1e8c` (sky), `db875f50` + `3084ebdc` (cascade shadows), `2d0cace6` (hair VBuffer), `456f02b5` (composite blend), and 3 heavy World G-Buffer pixel shaders (`3711fdad`, `43e24028`, `47ec4323`).
- **Windows Anti-Throttling (`EcoQoS OFF` + Hybrid P/E & Dual-CCD X3D):** Routes background disk, PSO compile, and audio threads to E-cores / secondary CCD without affecting single-CCD X3D chips, built with `Fat-LTO + CGU=1 + AVX2/FMA/BMI2 (x86-64-v3)`.
- **54 Xbox-Style Achievements (`1000G`):** Offline runtime interception in Normal & Native, native 4K D3D12 slide-in toast + procedural chime (golden rare shimmer for `50G+`), and the new **Trophies** page in the launcher.

<details>
<summary><b>Previous Releases (v0.11.1 · v0.11.0)</b></summary>

- **v0.11.1:** Fixed Native `recorder.rs` arena short-word handling on `t252` replacements (restoring full sunlit asphalt, night rain streets, and GI), retired faulty `7e39ed4b99383eeb.pixel`, added Native `SUN_TILES` & `NVIDIA_ALONE` guards, fixed locked-DLL auto-updates (`D3D12Core.dll`), migrated legacy themes to Dark/Light, and unified the in-game overlay branding.
- **v0.11.0:** Full SM 6.6 shader-replace parity inside Native `render.pack` (`37,977` programs, 0 unserved registers), NVIDIA Blackwell (`616–620`) OOM guard (`47 GB → 0.6 GB` peak RAM), zero-hitch `NtGetNextThread` enumeration, 64-entry L1 program cache + 8-shard `Programs`, `16×` AF static samplers, slim list barriers, `Beside 0x1843` Async Compute, and complete PS5 Pro DualSense USB+BT support.

</details>

<a id="benchmarks"></a>

### Verified 4K Benchmarks

> **Test Rig:** RTX 5070 12 GB · Ryzen 7 9800X3D · Native `3840×2160` · **100% Lossless** · Frame Generation **OFF** · VSync **OFF** (`VIrage 0.7.3`, `0` refused replacements, `0` dropped draws).

| Scenario & Preset | Baseline | **MOONSHINE (Fat-LTO · x86-64-v3)** | Gain |
|---|---:|---:|---:|
| **Pure Native 4K — Series X (NO DLSS / FSR / FG)** | 19.67 FPS *(FSR Native)* / 21.58 FPS | **27.58 FPS** (`36.25 ms` · `1%L 23.78` · `0.1%L 22.55` · `0` ≥50 ms) | **+40.2% (+27.8% vs no-FSR)** |
| **Pure Native 4K — PS5 Pro Max (All 59 Ultra Opts, NO DLSS/FG)** | 22.46 FPS | **24.71 FPS** (`40.47 ms` · `p50 39.73 ms` · `1%L 20.49`) | **+10.0% (`-4.04 ms/frame`)** |
| **4K Series X DLSS Perf — Vice City Downtown (HW RT + RR)** | 36.93 FPS | **38.39 FPS** (`0.1%L 24.17` · `max 41.39 ms` · `0` ≥50 ms) | **+4.0% (0 hitches)** |
| **4K Series X DLSS Perf — Fast Drive Streaming (HW RT + RR)** | 33.65 FPS | **36.44 FPS** (`p50 27.21 ms` · `1%L 21.24` · ≥50 ms `24→11`) | **+8.3% (`-54%` hitches)** |

### Quick Start (Portable)

1. Download **`MOONSHINE-v0.12.0-Portable.zip`** from [Releases](https://github.com/rayray1244/MOONSHINE-/releases/latest) and extract to any clean folder.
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

**MOONSHINE** — автономный портативный Direct3D 12 рантайм, минималистичный лаунчер и приватная RP-платформа для Windows x64, созданные ради **максимального FPS в нативном 4K, идеального фреймтайма без микрофризов, быстрого инкрементального кэша шейдеров, полноценного DualSense с PS5 Pro и 0% потери качества графики** — без урезания дальности прорисовки, теней, LOD и трассировки лучей.

### Главные возможности

| Направление | Что внутри |
|---|---|
| **Два D3D12-рендера (Обычный + Turbo Native)** | Переключение в 1 клик между стабильным **Обычным** и разогнанным **Native ПК-рендером** (`hustler-pc`): событийный `pc-landed` (`SetEventOnCompletion`), AVX2 streaming writes (`_mm256_stream_si256`), 8-шардовые + L1-кэши текстур и программ, O(1) барьеры, `16×` анизотропная фильтрация и Async Compute `Beside 0x1843`. |
| **Инкрементальный кэш шейдеров и автоочистка диска** | Больше никаких 30-минутных пересборок после каждого апдейта. Native работает из постоянной папки `<root>/live/larp.exe` (кэш NVIDIA `DXCache` / AMD `DxcCache` / Windows `D3DSCache` сохраняется!), переиспользует `render.pack` за **0.0 с** через hardlink при обновлениях кода, пересобирает только дельту (`--base-pack`) при правках шейдеров и сам удаляет старые многогигабайтные папки. В Обычном работает `warm-manifest-v3` с точечной инвалидацией. |
| **81 SM 6.6 Wave32 шейдер (172 активных HLSL)** | Оптимизированные 100% lossless-шейдеры (`-enable-16bit-types`, `0` ошибок `dxil.dll` на всех 5 профилях GPU / `25 904` программах): 9-битные ближние солнечные тени, тяжёлые World G-Buffer пиксельные шейдеры, каскадные тени, небо, волосы, material tiles (`34 барьера → 1`, `448+ LDS-атомиков → 0`) и авто-защита RTX 50 (`616–620`) от раздувания RAM (`47 ГБ → 0.6 ГБ`). |
| **54 Xbox-достижения (`1000G`)** | Полный офлайн-трекинг в Обычном и Native рендерах (`achievements.json`), фирменный 4K D3D12-тост со звуком (золотое свечение для редких `50G+` наград) и чистая страница **Достижения** под иконкой кубка в верхней панели лаунчера. |
| **Полный PS5 Pro DualSense (USB + Bluetooth)** | Адаптивные триггеры (`0–20` + `AlwaysOnStiffness`), HD аудио-хаптика (385-таповый Kaiser-sinc DSP, USB и BT `0x32`), встроенный динамик геймпада (с автоприглушением при подключении 3.5 мм гарнитуры), 6-осевой гироскоп (IMU) для прицеливания и руления, подсветка / LED / тачпад, телеметрия батареи в F10 и пресет **«PS5 Pro DualSense (Макс)»** в 1 клик. |
| **Минималистичный лаунчер, автоапдейтер и RP-студия** | Чистая навигация **Играть · Настройки · Сохранения**, 2 темы (**Чёрная / Белая**), **«Авто-настройка под ПК»**, автообновление с GitHub в 1 клик с проверкой `SHA256SUMS.txt`, отключение Windows EcoQoS + планировщик Hybrid P/E и Dual-CCD X3D, а также встроенный **RP-сервер** (`moonshine-server.exe`, в одиночной игре полностью спит). |

### Что нового в v0.12.0

- **Исправлены ближние солнечные тени (Обычный и Native):** поправлена 9-битная упаковка тайлов в 21 шейдере (включая `b8f3f7979d6bbc50`) и проверка bit-31 arena short-words в 4 `t252`-шейдерах (`191ecaed`, `b8f3f797`, `926c46ba`, `13698681`) — ближние тени под персонажами, машинами и зданиями снова идеально чёткие в обоих рендерах.
- **Инкрементальный кэш шейдеров и автоочистка диска:** постоянная папка `<root>/live/larp.exe` с атомарным откатом, переиспользование `render.pack` за **0.0 с** через hardlink, дельта-сборка `--base-pack` + `render.pack.meta`, автоматическое удаление старых `<32-hex>` папок и точечная инвалидация `warm-manifest-v3` в Обычном.
- **Turbo Native v2 (`hustler-pc`):** событийный `pc-landed`, lock-free 64 KiB bitmap страниц, AVX2 streaming writes, кэш временных буферов кадра, 8-шардовый + 64-слотовый L1-кэш текстур, O(1) барьеры, фоновое слияние copy-списков в `files_card` и 1-lookup `Views::buffer()`.
- **Волна 6 SM 6.6 Wave32 шейдеров (+9 новых → 81 promoted / 172 активных HLSL):** `bad01f53` (34 барьера → **1**, 448+ LDS-атомиков → **0**), `348e1e8c` (небо), `db875f50` + `3084ebdc` (каскадные тени), `2d0cace6` (волосы), `456f02b5` (композит) и 3 тяжёлых World G-Buffer пиксельных шейдера (`3711fdad`, `43e24028`, `47ec4323`).
- **Анти-троттлинг Windows (`EcoQoS OFF` + Hybrid P/E и Dual-CCD X3D):** умная раскладка фоновых потоков (чтение, компиляция PSO, звук) на E-ядра / второй CCD без ущерба для одночиплетных X3D, сборка `Fat-LTO + CGU=1 + AVX2/FMA/BMI2 (x86-64-v3)`.
- **54 Xbox-ачивки (`1000G`):** офлайн-перехват в Обычном и Native, нативный 4K D3D12-тост с фирменным звуком (золотой для `50G+`) и вкладка **Достижения** в лаунчере.

<details>
<summary><b>Прошлые релизы (v0.11.1 · v0.11.0)</b></summary>

- **v0.11.1:** Исправлена передача arena short-words в Native `recorder.rs` для `t252`-замен (полностью устранён чёрный асфальт и темнота мира), заблокирован дефектный `7e39ed4b99383eeb.pixel`, добавлены защиты `SUN_TILES` и `NVIDIA_ALONE`, исправлено автообновление занятых DLL (`D3D12Core.dll`), добавлена авто-миграция старых тем в Чёрную/Белую и единый ребрендинг оверлея.
- **v0.11.0:** Полный паритет SM 6.6 шейдер-замен в Native `render.pack` (`37 977` программ, `0` необслуженных регистров), защита NVIDIA Blackwell (`616–620`) от OOM (`47 ГБ → 0.6 ГБ` RAM), замена `CreateToolhelp32Snapshot` на `NtGetNextThread`, L1-кэш программ + 8-шардовый `Programs`, `16×` AF, облегчённые барьеры, `Beside 0x1843` Async Compute и полный PS5 Pro DualSense (USB + BT).

</details>

### Проверенные замеры в 4K

> **Стенд:** RTX 5070 12 ГБ · Ryzen 7 9800X3D · Натив `3840×2160` · **100% lossless** · Генерация кадров **ВЫКЛ** · VSync **ВЫКЛ** (`VIrage 0.7.3`, `0` отклонённых замен, `0` пропущенных отрисовок).

| Сценарий и пресет | База | **MOONSHINE (Fat-LTO · x86-64-v3)** | Прирост |
|---|---:|---:|---:|
| **Чистый Натив 4K — Series X (БЕЗ DLSS / FSR / FG)** | 19.67 FPS *(FSR Native)* / 21.58 FPS | **27.58 FPS** (`36.25 мс` · `1%L 23.78` · `0.1%L 22.55` · `0` ≥50 мс) | **+40.2% (+27.8% к без-FSR)** |
| **Чистый Натив 4K — Макс. PS5 Pro (все 59 Ultra-опций, БЕЗ DLSS/FG)** | 22.46 FPS | **24.71 FPS** (`40.47 мс` · `p50 39.73 мс` · `1%L 20.49`) | **+10.0% (`-4.04 мс/кадр`)** |
| **4K Series X DLSS Perf — Vice City Downtown (HW RT + RR)** | 36.93 FPS | **38.39 FPS** (`0.1%L 24.17` · `макс 41.39 мс` · `0` ≥50 мс) | **+4.0% (0 фризов)** |
| **4K Series X DLSS Perf — Fast Drive (езда, HW RT + RR)** | 33.65 FPS | **36.44 FPS** (`p50 27.21 мс` · `1%L 21.24` · ≥50 мс `24→11`) | **+8.3% (`-54%` фризов)** |

### Быстрый старт (Portable)

1. Скачай **`MOONSHINE-v0.12.0-Portable.zip`** из [Releases](https://github.com/rayray1244/MOONSHINE-/releases/latest) и распакуй в любую чистую папку.
2. **NVIDIA (RTX 20/30/40/50):** один раз запусти `Apply-NVIDIA-Profile-Admin.bat` от имени администратора.
3. Открой `moonshine-launcher.exe`, укажи папку с игрой (`game_scarlett_master.exe`) и нажми **«Авто-настройка под ПК»** (и **«PS5 Pro DualSense (Макс)»**, если играешь на DualSense).
4. Нажми **«Играть»** — переключаться между **Обычным** и **Native ПК-рендером** можно в любой момент в Настройках, а **F10** открывает живые настройки прямо в игре.
5. Все последующие версии ставятся в 1 клик прямо из лаунчера (**«Проверить обновления»**) с сохранением сейвов, настроек и кэша шейдеров.

---

<div align="center">
  <sub>Licensed under <a href="LICENSE">GPL-3.0-or-later</a> · See <a href="ATTRIBUTION.md">ATTRIBUTION.md</a> and <a href="native/NOTICE.md">native/NOTICE.md</a> for full license notices.</sub>
</div>
