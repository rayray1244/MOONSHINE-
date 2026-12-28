<div align="center">
  <img src="launcher/public/brand/icon.svg" alt="MOONSHINE" width="96" height="96" />
  <h1>MOONSHINE</h1>
  <p><b>100% Lossless Performance, Native PC Renderer &amp; Private RP Platform for GTA VI</b></p>
  <p>
    <code>Fat-LTO + AVX2/FMA/BMI2 (x86-64-v3)</code> ·
    <code>Normal + Native D3D12 Renderer</code> ·
    <code>FiveM-style RP Studio</code> ·
    <code>0% Visual Downgrade</code>
  </p>
</div>

---

## Что такое MOONSHINE

**MOONSHINE** — независимый форк с открытым исходным кодом, заточенный под **максимальную плавность, минимальные фризы и высокий ФПС без единого ухудшения графики** (100% lossless — без обрезки дальности, теней, LOD, отражений или RT), со встроенным **Native PC Renderer** и собственной платформой для **приватных RP-серверов с модами**.

- **Отвязан от чужих автообновлений:** лаунчер никогда не предложит перезаписать MOONSHINE сторонней сборкой.
- **Полная портативность:** файл `moonshine-portable.txt` изолирует сохранения, кэш шейдеров и конфиги от любых других сборок.
- **Чистая база:** объединяет все актуальные исправления апстрима (`1.1.3` / `1.1.4-beta.2` — фикс утечки 20 ГБ VRAM на AMD, фикс краша на ~12-й секунде, ReBAR, Path Tracing, Native Renderer) + эксклюзивные оптимизации MOONSHINE (Фазы 1–4) и редизайн лаунчера **Leonida Midnight Crescent Bay**.

---

## Реальные результаты бенчмарков (100% одинаковые настройки)

### 1. Стендовый прогон VIrage 0.7.3 (RTX 5070 + Ryzen 7 9800X3D)
> 4K `3840×2160`, Xbox Series X, DLSS Performance, Hardware RT, Ray Reconstruction ON, Full Reflections ON, **Frame Generation OFF**, все 6 зон `virage-reference`.

| Метрика (все 6 зон) | Baseline (`1.1.2-beta.2`) | **MOONSHINE** | Разница |
|---|---:|---:|---:|
| **1% Low FPS** | 19.31 FPS | **20.55 FPS** | **+6.4%** *(Port Gellhorn **+57.7%**)* |
| **0.1% Low FPS** | 11.36 FPS | **16.23 FPS** | **+42.9%** |
| **Макс. фриз (худший кадр)** | 466.0 мс | **74.2 мс** | **-84.1% (в 6.3× ниже)** |
| **Фризы ≥ 50 мс / мин** | 6.8 / мин | **5.1 / мин** | **-25.0%** |
| **Фризы ≥ 100 мс / мин** | 0.13 / мин | **0.00 / мин** | **-100% (ноль!)** |
| **Полный старт + 6 зон** | 12м 56с | **9м 36с** | **-3м 20с быстрее запуск** |

### 2. Живой тест на RTX 5080 + Ryzen 7 7700 (`3440×1440`, DLSS Ultra Quality)
- **В 4.2× меньше хитчей** в геймплее и **0 зависаний ≥ 100 мс** (против фризов до 1.18 с на старой 0.9.0).
- **-39% времени CPU на один draw call** и **-88% лишних сбросов Bind-буферов**.
- **-350 МБ VRAM** при более тяжёлой сцене и ультра-настройках.

---

## Главные фишки MOONSHINE

### Оптимизации без потери графики (Normal + Native)
- **Сборка `Fat-LTO + codegen-units=1 + x86-64-v3` (AVX2, FMA, BMI1, BMI2, POPCNT)** для всех бинарников ядра, лаунчера и Native Renderer.
- **Постоянный 3-поточный `DetilePool`** в `larp-formats` вместо спавна/убийства потоков ОС на каждой крупной текстуре (убирает микрофризы Windows Loader Lock).
- **Умный `mimalloc`** (purge delay `1500 мс` на ПК с `> 16 ГБ` ОЗУ вместо постоянных сбросов страниц каждые `200 мс`).
- **Высокоточный таймер кадров (`CREATE_WAITABLE_TIMER_HIGH_RESOLUTION`)** с `250 мкс` spin-tail вместо `1500 мкс` холостого кручения CPU.
- **Защита VRAM (`BIND_SPARE_FLOOR = 16 MiB`)** от каскадных рекрейтов буферов + разнесение `host::sweep()` на 10 фаз без 1 Гц пиков + развязка `MARKING` от `GIVING` в AMD Anti-Lag 2.
- **Ускоритель DXIL-шейдеров** (проверен `dxil.dll` на всех **188 835** шейдерах — **0 ошибок**):
  - Dataflow gen/kill сужение глобальных L1/L2 барьеров GPU + слияние непересекающихся флагов;
  - 128-битная склейка чтений памяти (`IMad`/`UMad` + CBuffer lane 0);
  - Разблокировка быстрого `fdiv`/RCP строго вне `strict_fp_cone`;
  - Схлопывание мелких pure-ALU ветвлений в branchless `Select` и группировка несмежных RGB/RGBA `Select` для пропуска тяжёлых текстурных чтений волной.

### Встроенный Native PC Renderer (`native/`)
- Прямой D3D12-рендер для ПК (RTX 30/40/50, RX 9000, Windows 10 22H2 / Windows 11) с поддержкой DLSS, Ray Reconstruction, FSR, XeSS и HDR — пересобран с **Fat-LTO + CGU=1 + `x86-64-v3`** и оптимизациями MOONSHINE.
- Переключается прямо в лаунчере: **Настройки → Графика → Экспериментальные → Рендерер (`Normal` / `Native`)**.

### MOONSHINE RP — Приватные RP-серверы и моддинг в стиле FiveM
- **Выделенный сервер `moonshine-server.exe`**: 20 Гц UDP-протокол `MSRP` + встроенный HTTP-раздатчик модов с автопроверкой SHA-256 и живой консолью (`reload`, `time`, `weather`, `traffic`, `crowd`, `say`, `announce`, `kick`, `players`).
- **1-Click RP Server & Modding Studio** прямо во вкладке **«RP Серверы»** лаунчера: создание сервера и мод-ресурсов в один клик, автозагрузка модов клиентами, локальный IPC-мост `127.0.0.1:27777` для `.dll`/`.asi`/Luau-скриптов.
- В одиночной игре сетевой слой полностью спит (`127.0.0.1` loopback-only).

---

## Быстрый старт (Portable)

1. На видеокартах **NVIDIA (RTX 20/30/40/50)** один раз запустите от имени администратора `Apply-NVIDIA-Profile-Admin.bat`.
2. Запустите `moonshine-launcher.exe` и укажите папку с GTA VI (`game_scarlett_master.exe`).
3. Для максимума ФПС в обычном режиме откройте **Настройки → Дополнительно → Производительность → «Потоки рендеринга» = `5`** (включает настоящий Async Compute).
4. Нажмите **«Подготовить шейдеры»** → **«Играть»** (или переключитесь на **Native Renderer** в настройках графики).
5. Для снятия чистой телеметрии запустите `Collect-Perf-Report.bat` — скрипт соберёт ZIP-отчёт с FPS/VRAM без личных данных (работает даже при запущенной игре).

---

## Сборка из исходников

Требуется Windows 10/11 x64, Rust (`rust-toolchain.toml` — `1.98.1`), Node.js + Corepack (`pnpm`), Windows SDK (`dxc.exe`).

```powershell
# 1. Ядро MOONSHINE + RP-сервер (Fat-LTO + AVX2/FMA/BMI2)
$env:RUSTFLAGS = "-C target-cpu=x86-64-v3"
cargo build --release --locked -p larp -p moonshine-rp-server

# 2. Лаунчер MOONSHINE (Tauri)
cd launcher
corepack pnpm install --frozen-lockfile
corepack pnpm run build
cd src-tauri
cargo build --release --locked

# 3. Оптимизированный Native Renderer (Fat-LTO + CGU=1 + x86-64-v3)
cd ../../native
cargo build --release --locked --target x86_64-pc-windows-msvc `
  -p hustler-game -p hustler-shadermaker -p hustler-packtool -p vodka-native
```

---

## Лицензия и благодарности

Проект распространяется под лицензией **GPL-3.0-or-later** (см. [LICENSE](LICENSE)).  
Основан на открытых наработках [Vodka Continued](https://git.gtahub.st/ClemEsBot1/vodka-continued) и [Hustler](native/NOTICE.md).
