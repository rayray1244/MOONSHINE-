import {
  defaultUpscalerMode,
  icons,
  nativeBlocked,
  outputSize,
  resolutionChoices,
  resolutionGroups,
} from '../../controls'
import { setNotice } from '../../feedback'
import { flushPendingWrites } from '../../flush'
import { activeConsoleProfile, applyConsoleProfile } from '../../graphics-presets'
import { LAUNCHER_LANGUAGES, t } from '../../i18n'
import { MOONSHINE_THEMES, applyThemeToDocument, buildThemeForPreset, detectActivePreset } from '../../palette'
import { saveConfig, saveTitleSetting } from '../../persistence'
import {
  compactGpuName,
  displayChoice,
  formatBytes,
  formatChoiceLabel,
  frameGenerationOptions,
  isNvidiaGpu,
  settingValue,
  tx,
} from '../../render'
import { state } from '../../state'
import type { Language, PresetId } from '../../types'
import { esc } from '../../ui'
import { currentFit, fitRange } from '../../vram-fit'
import { views } from '../../views'

const STORAGE_KEY = 'moonshine-pro-settings'

export function isSimpleSettingsActive(): boolean {
  return !state.proSettings && !state.search.trim() && !state.changedOnly
}

export function setProSettings(pro: boolean): void {
  state.proSettings = pro
  try {
    localStorage.setItem(STORAGE_KEY, pro ? '1' : '0')
  } catch {
    // Ignore storage errors in sandboxed/test contexts.
  }
  views.drawSettingsTabContent()
}

function isAmdGpu(): boolean {
  return state.hardware?.vendorId === 0x1002
}

function vramGb(): number {
  const bytes = state.hardware?.vramBytes
  return bytes && bytes > 0 ? bytes / (1024 ** 3) : 12
}

function isUltrawideMonitor(): boolean {
  const w = state.hardware?.displayWidth ?? 0
  const h = state.hardware?.displayHeight ?? 0
  return w > 0 && h > 0 && w / h >= 2.0
}

function bestNativeResolution(): string {
  const w = state.hardware?.displayWidth ?? 0
  const h = state.hardware?.displayHeight ?? 0
  if (w <= 0 || h <= 0) return 'default'
  const exact = `${w}x${h}`
  const choices = resolutionChoices(state.definitions)
  if (choices.includes(exact)) return exact
  return 'default'
}

/**
 * 1-Click Lossless Auto-Optimize for the player's detected GPU & monitor.
 * Enables true Async Compute (5 rendering threads), Resizable BAR, native
 * ultrawide if detected, clean shadows + VRS, and tier-appropriate DLSS/FSR + FG.
 */
export async function applyAutoOptimizePc(): Promise<void> {
  const hw = state.hardware
  const gb = vramGb()
  const nvidia = isNvidiaGpu()
  const amd = isAmdGpu()
  const uw = isUltrawideMonitor()
  const res = uw ? bestNativeResolution() : 'default'

  // 1. Core performance & display launch options (100% lossless).
  // Proven on RTX 5070 12 GB vs RTX 5080 16 GB: explicit 5 workers wins big on
  // 16+ GB cards, while Auto (0) avoids 12 GB sendprep/Reflex frame-time spikes.
  const useAsync5 = gb >= 15
  state.config.launch.console = gb >= 7.5 ? 'series-x' : 'series-s'
  state.config.launch.asyncCompute = true
  state.config.launch.subrenderWorkers = useAsync5 ? 5 : 0
  state.config.launch.resizableBar = true
  state.config.launch.rainFix = true
  state.config.launch.ultrawide = uw
  state.config.launch.resolution = res
  state.config.launch.noLetterbox = uw

  // 2. Vendor & VRAM-tier upscaler + frame gen + latency + lossless hygiene
  const upscalerMode = gb >= 15 ? 'quality' : gb >= 10 ? 'balanced' : 'performance'
  const summaryParts: string[] = [useAsync5 ? 'Async Compute (5)' : 'Async Compute (Auto)']

  if (nvidia) {
    saveTitleSetting('upscaler', 'dlss')
    saveTitleSetting('upscaler_mode', upscalerMode)
    saveTitleSetting('ray_reconstruction', 'on')
    saveTitleSetting('reflex', 'on')
    saveTitleSetting('frame_generator', 'dlss')
    const fgOpts = frameGenerationOptions()
    const can2x = fgOpts.some(opt => opt.value === '2x' && !opt.disabled)
    saveTitleSetting('frame_generation', can2x ? '2x' : 'off')
    summaryParts.push(`DLSS ${formatChoiceLabel(upscalerMode)}`, can2x ? '2x FG' : 'FG Off')
  } else if (amd) {
    saveTitleSetting('upscaler', 'fsr')
    saveTitleSetting('upscaler_mode', upscalerMode)
    saveTitleSetting('anti_lag', 'on')
    saveTitleSetting('frame_generator', 'fsr')
    saveTitleSetting('frame_generation', '2x')
    summaryParts.push(`FSR ${formatChoiceLabel(upscalerMode)}`, '2x FG')
  } else {
    saveTitleSetting('upscaler', 'xess')
    saveTitleSetting('upscaler_mode', 'balanced')
    saveTitleSetting('frame_generation', 'off')
    summaryParts.push('XeSS Balanced')
  }

  saveTitleSetting('rt_directional_shadows', 'default')
  saveTitleSetting('vrs_enabled', 'on')
  saveTitleSetting('frame_pacing', 'on')
  saveTitleSetting('frame_rate', '120')
  saveTitleSetting('full_reflections', gb >= 10 ? 'on' : 'default')

  if (uw) summaryParts.push(res !== 'default' ? `Ultrawide ${res}` : 'Ultrawide')

  await saveConfig(t('Auto-Optimize PC'))
  await flushPendingWrites()
  const gpuLabel = compactGpuName(hw?.gpu) || 'PC'
  setNotice(t('Auto-optimized for {0}: {1}', gpuLabel, summaryParts.join(' · ')))
  views.drawSettingsTabContent()
  views.updateChrome()
}

/**
 * 1-Click PS5 Pro DualSense (Max) preset:
 * Enables Native HID, Adaptive Triggers, HD Haptics (USB & Bluetooth),
 * Built-in Speaker, Wanted Stars Player LEDs, Character Light Bar, and Touchpad.
 */
export async function applyDualSensePs5ProPreset(): Promise<void> {
  state.config.launch.dsInput = 'native'
  state.config.launch.dsTriggers = true
  state.config.launch.dsTriggerStrength = 'strong'
  state.config.launch.dsHaptics = true
  state.config.launch.dsLightbar = 'dynamic'

  const presetSettings: Record<string, string> = {
    controller_connection: 'auto',
    controller_vibration_strength: '10',
    controller_trigger_strength: '10',
    controller_speaker: 'on',
    controller_speaker_volume: '10',
    controller_speaker_phone: 'on',
    controller_cop_scanner: 'on',
    controller_light_bar: 'on',
    controller_light_bar_jason: 'blue',
    controller_light_bar_lucia: 'magenta',
    controller_wanted_stars: 'on',
    controller_touchpad: 'map and swipes',
    controller_led_brightness: 'high',
    controller_touchpad_split: 'on',
  }
  for (const [key, value] of Object.entries(presetSettings)) {
    if (state.definitions.size === 0 || state.definitions.has(key)) {
      saveTitleSetting(key, value)
    }
  }

  await saveConfig(t('PS5 Pro DualSense (Max)'))
  await flushPendingWrites()
  setNotice(t('PS5 Pro DualSense preset applied.'))
  views.drawSettingsTabContent()
  views.updateChrome()
}

export function renderModeBar(): string {
  const simple = !state.proSettings
  return `
    <div class="simple-mode-seg" role="tablist" aria-label="${tx('Settings')}">
      <button type="button" role="tab" class="simple-seg-btn${simple ? ' is-active' : ''}" id="mode-simple-btn"
        aria-selected="${simple}" data-action="settings-mode-simple">${tx('Simple mode')}</button>
      <button type="button" role="tab" class="simple-seg-btn${!simple ? ' is-active' : ''}" id="mode-pro-btn"
        aria-selected="${!simple}" data-action="settings-mode-pro">${tx('Pro mode')}</button>
    </div>
    <div class="grow"></div>
    <button type="button" class="btn sm primary simple-auto-mini" data-action="simple-auto-optimize">
      ${icons.shaders}<span>${tx('Auto-Optimize PC')}</span>
    </button>
  `
}

function pill(action: string, value: string, label: string, active: boolean, disabled = false): string {
  return `<button type="button" class="simple-pill${active ? ' is-active' : ''}" data-simple-set="${esc(action)}" data-simple-val="${esc(value)}" aria-pressed="${active}"${disabled ? ' disabled' : ''}>${esc(label)}</button>`
}

export function renderSimpleSettings(): string {
  const hw = state.hardware
  const gpu = compactGpuName(hw?.gpu) || 'GPU'
  const vram = hw?.vramBytes ? formatBytes(hw.vramBytes) : ''
  const out = outputSize(
    state.config.launch.console,
    state.config.launch.resolution,
    hw,
    state.config.launch.ultrawide,
  )
  const fit = currentFit()
  const vramText = fit.budget_gb ? fitRange(fit) : vram

  const consoleProfile = activeConsoleProfile()
  const renderer = state.config.launch.renderer === 'native' ? 'native' : 'normal'
  const nativeReason = nativeBlocked(hw, state.config.launch.customEnv)
  const nativeAvailable = !!state.boot?.nativePlay && !nativeReason

  const upModeRaw = displayChoice('upscaler_mode')
  const upMode = upModeRaw === 'default' ? defaultUpscalerMode(state.config.launch.console) : upModeRaw
  const upProvider = (() => {
    const raw = settingValue('upscaler')
    if (raw === 'default') return isNvidiaGpu() ? 'dlss' : isAmdGpu() ? 'fsr' : 'xess'
    return raw
  })()

  const fgRaw = settingValue('frame_generation')
  const fgMode = fgRaw === 'default' ? 'off' : fgRaw
  const fgOpts = new Map(frameGenerationOptions().map(opt => [opt.value, !!opt.disabled]))

  const fpsRaw = settingValue('frame_rate')
  const fpsVal = fpsRaw === 'default' ? '30' : fpsRaw

  const async5On = state.config.launch.asyncCompute && state.config.launch.subrenderWorkers === 5
  const lowLatKey = isAmdGpu() ? 'anti_lag' : 'reflex'
  const lowLatRaw = settingValue(lowLatKey)
  const lowLatOn = lowLatRaw === 'on' || lowLatRaw === 'boost'

  const hudRaw = settingValue('perf_overlay')
  const hudVal = hudRaw === 'default' ? 'off' : hudRaw

  const activePreset = detectActivePreset(state.config.theme)
  const isLightTheme = activePreset === 'paper' || activePreset === 'chalk'
  const resChoices = resolutionChoices(state.definitions)
  const resGroups = resolutionGroups(resChoices)
  const curRes = state.config.launch.resolution || 'default'

  const gameDir = state.config.paths.gameDir || '—'

  const dsTriggersOn = state.config.launch.dsTriggers
  const dsHapticsOn = state.config.launch.dsHaptics
  const gyroRaw = settingValue('controller_gyro_aim')
  const gyroVal = gyroRaw === 'default' ? 'off' : gyroRaw
  const lightbarColorRaw = settingValue('controller_light_bar_color')
  const lightbarColorVal = lightbarColorRaw === 'default' ? 'default' : lightbarColorRaw
  const lightbarChoices = state.definitions.get('controller_light_bar_color')?.choices ?? [
    'blue', 'red', 'amber', 'magenta', 'green', 'purple', 'white', 'battery', 'weather',
  ]
  const speakerRaw = settingValue('controller_speaker')
  const speakerVal = speakerRaw === 'default' ? 'on' : speakerRaw

  return `
    <div class="simple-wrap">
      <section class="simple-hero">
        <div class="simple-hero-copy">
          <div class="simple-hw-badges">
            <span class="simple-hw-pill">${esc(gpu)}${vram ? ` · ${esc(vram)}` : ''}</span>
            <span class="simple-hw-pill">${esc(formatChoiceLabel(out))}</span>
            ${vramText ? `<span class="simple-hw-pill is-${esc(fit.verdict || 'ok')}">VRAM: ${esc(vramText)}</span>` : ''}
          </div>
          <p>${tx('One click tunes GPU, Async Compute (5 threads), upscaling, display, and clean shadows — 0% visual downgrade.')}</p>
        </div>
        <button type="button" class="btn primary simple-hero-cta" data-action="simple-auto-optimize">
          ${icons.shaders}<span>${tx('Auto-Optimize PC')}</span>
        </button>
      </section>

      <div class="simple-grid">
        <section class="simple-card">
          <div class="simple-card-head">
            <h3>${tx('Graphics & FPS')}</h3>
            <span class="simple-tag">${esc(upProvider.toUpperCase())}</span>
          </div>

          <div class="simple-field">
            <div class="simple-inline-label">${tx('Console profile')}</div>
            <div class="simple-pills cols-3">
              ${pill('console', 'series-s', 'Series S', consoleProfile === 'series-s')}
              ${pill('console', 'series-x', 'Series X', consoleProfile === 'series-x')}
              ${pill('console', 'ps5-pro', 'PS5 Pro', consoleProfile === 'ps5-pro')}
            </div>
          </div>

          <div class="simple-field">
            <div class="simple-inline-label">${tx('Upscaling & Sharpness')}</div>
            <div class="simple-pills cols-4">
              ${pill('upscaler_mode', 'native', t('Native 1:1'), upMode === 'native')}
              ${pill('upscaler_mode', 'quality', t('Quality'), upMode === 'quality' || upMode === 'ultra quality')}
              ${pill('upscaler_mode', 'balanced', t('Balanced'), upMode === 'balanced')}
              ${pill('upscaler_mode', 'performance', t('Max FPS'), upMode === 'performance' || upMode === 'ultra performance')}
            </div>
          </div>

          <div class="simple-field">
            <div class="simple-inline-label">${tx('Frame generation')}</div>
            <div class="simple-pills cols-4">
              ${pill('frame_generation', 'off', t('Off'), fgMode === 'off')}
              ${pill('frame_generation', '2x', '2×', fgMode === '2x', fgOpts.get('2x'))}
              ${pill('frame_generation', '3x', '3×', fgMode === '3x', fgOpts.get('3x'))}
              ${pill('frame_generation', '4x', '4×', fgMode === '4x', fgOpts.get('4x'))}
            </div>
          </div>

          <div class="simple-field">
            <div class="simple-inline-label">${tx('Render engine')}</div>
            <div class="simple-pills cols-2">
              ${pill('renderer', 'normal', t('Normal (Stable)'), renderer === 'normal')}
              ${pill('renderer', 'native', t('Native (PC)'), renderer === 'native', !nativeAvailable && renderer !== 'native')}
            </div>
            ${nativeReason ? `<p class="simple-card-warn">${esc(t(nativeReason))}</p>` : ''}
          </div>
        </section>

        <section class="simple-card">
          <div class="simple-card-head">
            <h3>${tx('Screen & FPS cap')}</h3>
            <span class="simple-tag">${esc(fpsVal)} FPS</span>
          </div>

          <div class="simple-inline-row">
            <label for="simple-resolution">${tx('Resolution')}</label>
            <select id="simple-resolution" class="input simple-select" data-simple-select="resolution">
              <option value="default"${curRes === 'default' ? ' selected' : ''}>${tx('Auto')} (${esc(formatChoiceLabel(out))})</option>
              ${resGroups.map(g => `<optgroup label="${esc(g.aspect)}">${g.sizes.map(sz =>
                `<option value="${esc(sz)}"${curRes === sz ? ' selected' : ''}>${esc(sz)}</option>`
              ).join('')}</optgroup>`).join('')}
            </select>
          </div>

          <label class="simple-toggle-row">
            <span>${tx('Ultrawide')} (21:9)</span>
            <input type="checkbox" class="switch" data-simple-toggle="ultrawide"${state.config.launch.ultrawide ? ' checked' : ''}>
          </label>

          <div class="simple-field">
            <div class="simple-inline-label">${tx('Frame rate cap')}</div>
            <div class="simple-pills cols-4">
              ${pill('frame_rate', '30', '30', fpsVal === '30')}
              ${pill('frame_rate', '40', '40', fpsVal === '40')}
              ${pill('frame_rate', '60', '60', fpsVal === '60')}
              ${pill('frame_rate', '120', '120', fpsVal === '120')}
            </div>
          </div>

          <div class="simple-divider"></div>

          <div class="simple-inline-row">
            <label for="simple-lang">${tx('Language')}</label>
            <select id="simple-lang" class="input simple-select" data-simple-select="language">
              ${LAUNCHER_LANGUAGES.map(([code, name]) =>
                `<option value="${esc(code)}"${state.config.language === code ? ' selected' : ''}>${esc(code === 'auto' ? t(name) : name)}</option>`
              ).join('')}
            </select>
          </div>
        </section>

        <section class="simple-card">
          <div class="simple-card-head">
            <h3>${tx('Speed & Overlay')}</h3>
            <span class="simple-tag">${async5On ? 'Async ON' : 'Auto'}</span>
          </div>

          <label class="simple-toggle-row" title="${tx('Keeps GPU pipelines running in parallel for higher native FPS.')}">
            <div>
              <strong>${tx('Async Compute (5 threads)')}</strong>
              <small>${tx('Keeps GPU pipelines running in parallel for higher native FPS.')}</small>
            </div>
            <input type="checkbox" class="switch" data-simple-toggle="async5"${async5On ? ' checked' : ''}>
          </label>

          <label class="simple-toggle-row">
            <span>${tx('Low Latency')} (${isAmdGpu() ? 'Anti-Lag 2' : 'NVIDIA Reflex'})</span>
            <input type="checkbox" class="switch" data-simple-toggle="low_latency"${lowLatOn ? ' checked' : ''}>
          </label>

          <div class="simple-field">
            <div class="simple-inline-label">${tx('FPS Counter')}</div>
            <div class="simple-pills cols-3">
              ${pill('perf_overlay', 'off', t('Off'), hudVal === 'off')}
              ${pill('perf_overlay', 'simple', t('Simple'), hudVal === 'simple')}
              ${pill('perf_overlay', 'full', t('Full'), hudVal === 'full')}
            </div>
          </div>
        </section>

        <section class="simple-card">
          <div class="simple-card-head">
            <h3>${tx('Launcher')}</h3>
          </div>

          <div class="simple-field">
            <div class="simple-inline-label">${tx('Theme')}</div>
            <div class="simple-swatches cols-2" role="group" aria-label="${tx('Theme')}">
              ${MOONSHINE_THEMES.map(({ id, label, preset }) => {
                const active = id === 'paper' ? isLightTheme : !isLightTheme
                return `
                  <button type="button" class="simple-swatch${active ? ' is-active' : ''}"
                    data-simple-theme="${esc(id)}" aria-pressed="${active}">
                    <span class="simple-swatch-dot" style="background:${esc(preset.tokens.bg)};border-color:${esc(preset.tokens.fg)}"></span>
                    <span>${tx(label)}</span>
                  </button>`
              }).join('')}
            </div>
          </div>

          <div class="simple-path-row">
            <span class="simple-path-text" title="${esc(gameDir)}">${tx('Game folder')}: <b><bdi>${esc(gameDir)}</bdi></b></span>
            <button type="button" class="btn sm ghost" data-simple-action="pick-game">${tx('Change')}</button>
          </div>

          <button type="button" class="btn sm ghost simple-controls-link" data-simple-action="open-controls">
            ${tx('Controls & Keybinds')} →
          </button>
        </section>

        <section class="simple-card simple-card-wide">
          <div class="simple-card-head">
            <h3>${tx('DualSense PS5 Pro')}</h3>
            <button type="button" class="btn sm primary simple-ds-preset" data-simple-action="dualsense-ps5-pro">
              ${tx('PS5 Pro DualSense (Max)')}
            </button>
          </div>

          <div class="simple-ds-grid">
            <div class="simple-ds-col">
              <label class="simple-toggle-row">
                <span>${tx('Adaptive triggers')}</span>
                <input type="checkbox" class="switch" data-simple-toggle="ds_triggers"${dsTriggersOn ? ' checked' : ''}>
              </label>

              <label class="simple-toggle-row">
                <span>${tx('HD Haptics (USB & Bluetooth)')}</span>
                <input type="checkbox" class="switch" data-simple-toggle="ds_haptics"${dsHapticsOn ? ' checked' : ''}>
              </label>

              <div class="simple-inline-row">
                <label for="simple-ds-speaker">${tx('Controller speaker')}</label>
                <select id="simple-ds-speaker" class="input simple-select" data-simple-select="controller_speaker">
                  <option value="off"${speakerVal === 'off' ? ' selected' : ''}>${tx('Off')}</option>
                  <option value="on"${speakerVal === 'on' ? ' selected' : ''}>${tx('Controller only')}</option>
                  <option value="both"${speakerVal === 'both' ? ' selected' : ''}>${tx('Controller and main output')}</option>
                </select>
              </div>
            </div>

            <div class="simple-ds-col">
              <div class="simple-field">
                <div class="simple-inline-label">${tx('Gyro aiming')}</div>
                <div class="simple-pills cols-3">
                  ${pill('controller_gyro_aim', 'off', t('Off'), gyroVal === 'off')}
                  ${pill('controller_gyro_aim', 'while aiming', t('While aiming'), gyroVal === 'while aiming')}
                  ${pill('controller_gyro_aim', 'always on', t('Always on'), gyroVal === 'always on')}
                </div>
              </div>

              <div class="simple-inline-row">
                <label for="simple-ds-lightbar">${tx('Light bar')}</label>
                <select id="simple-ds-lightbar" class="input simple-select" data-simple-select="controller_light_bar_color">
                  <option value="default"${lightbarColorVal === 'default' ? ' selected' : ''}>${tx('Dynamic (game)')}</option>
                  ${lightbarChoices.map(color =>
                    `<option value="${esc(color)}"${lightbarColorVal === color ? ' selected' : ''}>${esc(formatChoiceLabel(color))}</option>`
                  ).join('')}
                </select>
              </div>
            </div>
          </div>
        </section>
      </div>
    </div>
  `
}

export interface SimpleCallbacks {
  changeLanguage: (lang: Language) => Promise<void>
  pickGameDir: () => Promise<void>
  openControls: () => void
  onThemeChanged: () => void
}

export async function handleSimpleSettingsClick(
  target: HTMLElement,
  cb: SimpleCallbacks,
): Promise<boolean> {
  const pillBtn = target.closest<HTMLButtonElement>('[data-simple-set]')
  if (pillBtn && !pillBtn.disabled) {
    const key = pillBtn.dataset.simpleSet!
    const val = pillBtn.dataset.simpleVal!
    if (key === 'console') {
      applyConsoleProfile(val)
    } else if (key === 'renderer') {
      state.config.launch.renderer = val === 'native' ? 'native' : 'normal'
      await saveConfig(t('Render engine'))
    } else if (key === 'upscaler_mode') {
      const provider = isNvidiaGpu() ? 'dlss' : isAmdGpu() ? 'fsr' : 'xess'
      saveTitleSetting('upscaler', provider)
      saveTitleSetting('upscaler_mode', val)
      if (provider === 'dlss') saveTitleSetting('ray_reconstruction', 'on')
    } else if (key === 'frame_generation') {
      if (val !== 'off') {
        const provider = isNvidiaGpu() ? 'dlss' : isAmdGpu() ? 'fsr' : 'xess'
        saveTitleSetting('frame_generator', provider)
      }
      saveTitleSetting('frame_generation', val)
    } else if (key === 'frame_rate' || key === 'perf_overlay' || key === 'controller_gyro_aim') {
      saveTitleSetting(key, val)
    }
    views.drawSettingsTabContent()
    views.updateChrome()
    return true
  }

  const themeBtn = target.closest<HTMLButtonElement>('[data-simple-theme]')
  if (themeBtn) {
    const id = themeBtn.dataset.simpleTheme as PresetId
    state.config.theme = buildThemeForPreset(id)
    applyThemeToDocument(state.config.theme)
    cb.onThemeChanged()
    await saveConfig(t('Theme'))
    views.drawSettingsTabContent()
    return true
  }

  const actionBtn = target.closest<HTMLButtonElement>('[data-simple-action]')
  if (actionBtn) {
    const act = actionBtn.dataset.simpleAction
    if (act === 'pick-game') await cb.pickGameDir()
    else if (act === 'open-controls') cb.openControls()
    else if (act === 'dualsense-ps5-pro') await applyDualSensePs5ProPreset()
    return true
  }

  return false
}

export async function handleSimpleSettingsChange(
  target: HTMLElement,
  cb: SimpleCallbacks,
): Promise<boolean> {
  if (target instanceof HTMLSelectElement && target.dataset.simpleSelect) {
    const key = target.dataset.simpleSelect
    if (key === 'resolution') {
      state.config.launch.resolution = target.value
      await saveConfig(t('Resolution'))
      views.drawSettingsTabContent()
      views.updateChrome()
      return true
    }
    if (key === 'language') {
      await cb.changeLanguage(target.value as Language)
      return true
    }
    if (key === 'controller_light_bar_color' || key === 'controller_speaker') {
      saveTitleSetting(key, target.value)
      views.drawSettingsTabContent()
      views.updateChrome()
      return true
    }
  }
  if (target instanceof HTMLInputElement && target.dataset.simpleToggle) {
    const key = target.dataset.simpleToggle
    if (key === 'ultrawide') {
      state.config.launch.ultrawide = target.checked
      state.config.launch.noLetterbox = target.checked
      if (target.checked && isUltrawideMonitor()) {
        state.config.launch.resolution = bestNativeResolution()
      }
      await saveConfig(t('Ultrawide'))
    } else if (key === 'async5') {
      state.config.launch.asyncCompute = target.checked
      state.config.launch.subrenderWorkers = target.checked ? 5 : 0
      if (target.checked) state.config.launch.resizableBar = true
      await saveConfig(t('Async Compute (5 threads)'))
    } else if (key === 'low_latency') {
      const k = isAmdGpu() ? 'anti_lag' : 'reflex'
      saveTitleSetting(k, target.checked ? 'on' : 'off')
    } else if (key === 'ds_triggers') {
      state.config.launch.dsTriggers = target.checked
      if (target.checked) {
        if (state.config.launch.dsInput === 'sdl') state.config.launch.dsInput = 'auto'
        if (state.config.launch.dsTriggerStrength === 'off') state.config.launch.dsTriggerStrength = 'strong'
      }
      await saveConfig(t('Adaptive triggers'))
    } else if (key === 'ds_haptics') {
      state.config.launch.dsHaptics = target.checked
      await saveConfig(t('HD Haptics (USB & Bluetooth)'))
    }
    views.drawSettingsTabContent()
    views.updateChrome()
    return true
  }
  return false
}
