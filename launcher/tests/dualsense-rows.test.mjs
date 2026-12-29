import assert from 'node:assert/strict'
import { readFileSync, readdirSync } from 'node:fs'
import { registerHooks } from 'node:module'
import test from 'node:test'
import { runInNewContext } from 'node:vm'
import ts from 'typescript'
import { hdrSliderFields } from '../src/controls.ts'
import { setLanguage, t } from '../src/i18n.ts'
import { launcherScript, statements } from './launcher-source.mjs'

// Resolve the extensionless imports that Vite normally handles.
registerHooks({
  resolve(specifier, context, next) {
    return next(specifier.startsWith('.') && !specifier.endsWith('.ts') ? specifier + '.ts' : specifier, context)
  },
})
globalThis.document ??= { documentElement: {} }
const { groups } = await import('../src/pages/settings/sections.ts')
const read = path => readFileSync(new URL('../' + path, import.meta.url), 'utf8').replaceAll('\r\n', '\n')
const languages = readdirSync(new URL('../src/locales/', import.meta.url)).filter(name => name.endsWith('.ts')).map(name => name.slice(0, -3))
const esc = text => String(text).replaceAll('&', '&amp;').replaceAll('"', '&quot;').replaceAll('<', '&lt;')

// What the launcher gets from settings.rs for the keys these tests draw.
const strengths = ['1', '2', '3', '4', '5', '6', '7', '8', '9', '10']
const connection = { key: 'controller_connection', label: 'Controller connection', defaultDetail: 'auto', choices: ['auto', 'bluetooth', 'usb'] }
const definitions = [
  connection,
  { key: 'controller_vibration_strength', label: 'Vibration strength', defaultDetail: '10', choices: ['off', ...strengths] },
  { key: 'controller_haptics_boost', label: 'Haptics boost', defaultDetail: 'off', choices: ['off', 'low', 'medium', 'high', 'max'] },
  { key: 'controller_trigger_strength', label: 'Trigger strength', defaultDetail: '10', choices: strengths },
  { key: 'controller_trigger_aim', label: 'Aim trigger', defaultDetail: 'match trigger strength', choices: ['off', ...strengths] },
  { key: 'shadow_resolution', label: 'Shadow resolution', defaultDetail: '2048', choices: ['1024'] },
]

function fixture(values = {}) {
  const names = ['renderTitleSettingRow', 'formatChoiceLabel', 'isAutoDefault', 'defaultChoiceLabel', 'displayChoice', 'isTitleModified', 'settingValue']
  const nodes = statements.filter(node => ts.isFunctionDeclaration(node) && names.includes(node.name?.text) ||
    ts.isVariableStatement(node) && node.declarationList.declarations[0].name.getText() === 'TITLE_CASE')
  const state = {
    config: { launch: {} }, values, pendingSettingWrites: {}, definitions: new Map(definitions.map(def => [def.key, def])),
    isNvidiaGpu: () => true, isBinarySwitchDef: () => false, percentageKeys: new Set(), getFieldDimState: () => ({ disabled: false }),
    titleSwitchOff: {}, segmentedTitleControls: {}, friendlyDescriptions: {}, hdrSliderFields, icons: {},
    t, esc, tx: (...args) => esc(t(...args)),
  }
  runInNewContext(launcherScript(nodes.map(node => node.getText().replace(/^export /, '')).join('\n')), state)
  return key => {
    const row = state.renderTitleSettingRow(state.definitions.get(key))
    return {
      options: [...row.matchAll(/<option value="([^"]*)"( selected)?>([^<]*)</g)].map(([, value, selected, text]) => ({ value, text, selected: !!selected })),
      modified: row.includes('is-modified'),
    }
  }
}

test('DualSense rows say Default (...), the others Auto (...), in every language', async () => {
  const first = key => fixture()(key).options[0]
  const expected = { controller_vibration_strength: 'Default (10)', controller_haptics_boost: 'Default (Off)', controller_trigger_strength: 'Default (10)', controller_trigger_aim: 'Match trigger strength', shadow_resolution: 'Auto (2048)' }
  await setLanguage('en', null)
  // Only the text: what is saved is the default as before.
  for (const [key, text] of Object.entries(expected)) assert.deepEqual(first(key), { value: 'default', text, selected: true })
  for (const code of languages) {
    await setLanguage(code, null)
    assert.equal(first('controller_vibration_strength').text, esc(t('Default ({0})', '10')), code)
    assert.notEqual(t('Default ({0})', '10'), 'Default (10)', code)
    assert.notEqual(t('Haptics boost'), 'Haptics boost', code)
    assert.deepEqual(fixture()('controller_haptics_boost').options.map(o => o.text).slice(1), ['Off', 'Low', 'Medium', 'High', 'Max'].map(w => esc(t(w))), code)
    assert.equal(first('shadow_resolution').text, esc(t('Auto ({0})', '2048')), code)
    assert.notEqual(t('Match trigger strength'), 'Match trigger strength', code)
  }
  await setLanguage('en', null)
})

test('where Auto is a real choice it says Auto and is in the list once', async () => {
  await setLanguage('en', null)
  const list = [['default', 'Auto'], ['bluetooth', 'Bluetooth'], ['usb', 'USB']]
  for (const [value, selected, modified] of [[undefined, 'default', false], ['auto', 'default', false], ['usb', 'usb', true]]) {
    // F10 can have saved auto itself.
    const row = fixture(value ? { controller_connection: value } : {})('controller_connection')
    assert.deepEqual(row.options.map(({ value, text }) => [value, text]), list)
    assert.equal(row.options.find(option => option.selected).value, selected)
    assert.equal(row.modified, modified, String(value))
  }
})

test('each F10 DualSense option sits once in Controls, before the launch-time Controller group', () => {
  // The buttons' rows (what each presses, the Edge's back buttons) are the Controller page's.
  const keys = [...read('../crates/larp-game/src/settings.rs').matchAll(/key: "(controller_\w+)"/g)].map(m => m[1])
    .filter(key => !key.startsWith('controller_remap_') && !key.startsWith('controller_edge_'))
  assert.ok(keys.length > 0)
  const controls = groups.controls
  const before = controls.slice(0, controls.findIndex(([label]) => label === 'Controller')).flatMap(([, keys]) => keys)
  for (const key of keys) assert.equal(before.filter(k => k === key).length, 1, key)
  assert.equal(controls.at(-1)[0], 'Controller')
})

test('SDL mode dims speaker, mute, connection, LED brightness, and gyro rows while keeping haptics enabled', () => {
  const fn = statements.find(node => ts.isFunctionDeclaration(node) && node.name?.text === 'getFieldDimState')
  const ctx = {
    config: { launch: { dsInput: 'sdl', dsTriggers: true, resolution: 'default' } },
    hardware: {},
    isNvidiaGpu: () => true, isAmdGpu: () => false, settingValue: () => 'default',
    nativeBlocked: () => '', hdrSliderFields, friendlyDescriptions: {}, nvidiaDriver: () => 580,
    unlockerRelevant: () => false, frameGenProvider: () => 'none', neuralRenderingGpu: () => true,
    t,
  }
  runInNewContext(launcherScript(fn.getText().replace(/^export /, '')), ctx)
  for (const key of [
    'controller_connection', 'controller_speaker', 'controller_speaker_volume',
    'controller_mute_button', 'controller_speaker_phone', 'controller_cop_scanner',
    'controller_led_brightness', 'controller_gyro_aim', 'controller_gyro_sensitivity',
    'controller_gyro_invert_y', 'controller_gyro_ratchet', 'controller_gyro_steering',
  ]) {
    assert.equal(ctx.getFieldDimState(key).disabled, true, key)
  }
  assert.equal(ctx.getFieldDimState('dsHaptics').disabled, false)
})

test('DualSense haptics copy covers both USB and Bluetooth and PS5 Pro visual quality stays untouched', async () => {
  const { launchFields } = await import('../src/controls.ts')
  const { settingCopy } = await import('../src/pages/settings/copy.ts')
  const dsHaptics = launchFields.find(f => f.key === 'dsHaptics')
  assert.doesNotMatch(dsHaptics.label, /\(USB\)/i)
  assert.match(dsHaptics.description, /USB or Bluetooth/i)
  assert.doesNotMatch(settingCopy.dsHaptics.description, /Requires a USB connection/i)
  assert.match(settingCopy.dsHaptics.description, /USB or Bluetooth/i)
  assert.match(read('src/graphics-presets.ts'), /vrs_enabled:\s*'off'/)
})

test('Simple Mode ultrawide sets noLetterbox=true and DualSense PS5 Pro card + preset work cleanly', async () => {
  const simpleFile = read('src/pages/settings/simple.ts')
  const src = ts.createSourceFile('simple.ts', simpleFile, ts.ScriptTarget.Latest, true)
  const code = src.statements
    .filter(node => !ts.isImportDeclaration(node))
    .map(node => node.getText().replace(/^export /, ''))
    .join('\n')
  const savedTitle = {}
  const notices = []
  const HTMLInputElement = class {}
  const HTMLSelectElement = class {}
  const ctx = {
    HTMLInputElement,
    HTMLSelectElement,
    proSettings: false,
    search: '',
    changedOnly: false,
    hardware: { vendorId: 0x10de, gpu: 'NVIDIA GeForce RTX 5080', vramBytes: 16 * 1024 ** 3, displayWidth: 3440, displayHeight: 1440 },
    boot: { nativePlay: true },
    definitions: new Map([
      ['resolution', { choices: ['3440x1440', '2560x1440', '1920x1080'] }],
      ['controller_light_bar_color', { choices: ['blue', 'red', 'amber', 'magenta', 'green', 'purple', 'white', 'battery', 'weather'] }],
      ['controller_led_brightness', { choices: ['low', 'medium', 'high'] }],
      ['controller_touchpad_split', { choices: ['off', 'on'] }],
      ['controller_connection', { choices: ['auto', 'bluetooth', 'usb'] }],
      ['controller_vibration_strength', { choices: ['off', '10'] }],
      ['controller_trigger_strength', { choices: ['off', '10'] }],
      ['controller_speaker', { choices: ['off', 'on', 'both'] }],
      ['controller_speaker_volume', { choices: ['10'] }],
      ['controller_speaker_phone', { choices: ['off', 'on'] }],
      ['controller_cop_scanner', { choices: ['off', 'on'] }],
      ['controller_light_bar', { choices: ['off', 'on'] }],
      ['controller_light_bar_jason', { choices: ['blue'] }],
      ['controller_light_bar_lucia', { choices: ['magenta'] }],
      ['controller_wanted_stars', { choices: ['off', 'on'] }],
      ['controller_touchpad', { choices: ['off', 'map and swipes'] }],
    ]),
    config: {
      language: 'ru',
      theme: { preset: 'obsidian', colors: {} },
      paths: { gameDir: 'C:\\Game' },
      launch: {
        console: 'series-x', renderer: 'normal', resolution: 'default', ultrawide: false, noLetterbox: false,
        asyncCompute: false, subrenderWorkers: 0, resizableBar: true, rainFix: true,
        dsInput: 'auto', dsTriggers: false, dsTriggerStrength: 'off', dsHaptics: false, dsLightbar: 'off',
      },
    },
    defaultUpscalerMode: () => 'quality',
    icons: { shaders: '' },
    nativeBlocked: () => '',
    outputSize: () => '3440x1440',
    resolutionChoices: () => ['3440x1440', '2560x1440', '1920x1080'],
    resolutionGroups: () => [{ aspect: '21:9', sizes: ['3440x1440'] }],
    setNotice: msg => notices.push(msg),
    flushPendingWrites: async () => {},
    activeConsoleProfile: () => 'series-x',
    applyConsoleProfile() {},
    LAUNCHER_LANGUAGES: [['ru', 'Русский'], ['en', 'English']],
    MOONSHINE_THEMES: [{ id: 'obsidian', label: 'Dark', preset: { tokens: { bg: '#000', fg: '#fff' } } }],
    applyThemeToDocument() {},
    buildThemeForPreset: () => ({ preset: 'obsidian', colors: {} }),
    detectActivePreset: () => 'obsidian',
    saveConfig: async () => {},
    saveTitleSetting: (k, v) => { savedTitle[k] = v },
    compactGpuName: g => g,
    displayChoice: () => 'quality',
    formatBytes: () => '16 GiB',
    formatChoiceLabel: s => s,
    frameGenerationOptions: () => [{ value: '2x', disabled: false }],
    isNvidiaGpu: () => true,
    settingValue: k => savedTitle[k] ?? 'default',
    currentFit: () => ({ verdict: 'ok' }),
    fitRange: () => '',
    drawSettingsTabContent() {},
    updateChrome() {},
    t, esc, tx: (...args) => esc(t(...args)),
  }
  runInNewContext(launcherScript(code), ctx)

  // 1. Ultrawide Auto-Optimize must set noLetterbox = true on ultrawide monitors.
  await ctx.applyAutoOptimizePc()
  assert.equal(ctx.config.launch.ultrawide, true)
  assert.equal(ctx.config.launch.noLetterbox, true)
  assert.equal(ctx.config.launch.resolution, '3440x1440')

  // Non-ultrawide Auto-Optimize sets noLetterbox = false.
  ctx.hardware.displayWidth = 1920
  ctx.hardware.displayHeight = 1080
  await ctx.applyAutoOptimizePc()
  assert.equal(ctx.config.launch.ultrawide, false)
  assert.equal(ctx.config.launch.noLetterbox, false)

  // Toggling ultrawide switch keeps noLetterbox aligned with ultrawide.
  const toggle = Object.assign(new HTMLInputElement(), { dataset: { simpleToggle: 'ultrawide' }, checked: true })
  await ctx.handleSimpleSettingsChange(toggle, {})
  assert.equal(ctx.config.launch.ultrawide, true)
  assert.equal(ctx.config.launch.noLetterbox, true)

  // 2. Render Simple Mode in Russian and verify DualSense PS5 Pro card & localized preset label.
  await setLanguage('ru', null)
  const html = ctx.renderSimpleSettings()
  assert.ok(html.includes('DualSense PS5 Pro'))
  assert.ok(html.includes('PS5 Pro DualSense (Максимум)'))
  assert.ok(html.includes('data-simple-toggle="ds_triggers"'))
  assert.ok(html.includes('data-simple-toggle="ds_haptics"'))
  assert.ok(html.includes('data-simple-set="controller_gyro_aim"'))
  assert.ok(html.includes('data-simple-select="controller_light_bar_color"'))
  assert.ok(html.includes('data-simple-select="controller_speaker"'))

  // 3. Clicking 1-click PS5 Pro DualSense preset enables the complete native DualSense stack.
  await ctx.applyDualSensePs5ProPreset()
  assert.equal(ctx.config.launch.dsInput, 'native')
  assert.equal(ctx.config.launch.dsTriggers, true)
  assert.equal(ctx.config.launch.dsTriggerStrength, 'strong')
  assert.equal(ctx.config.launch.dsHaptics, true)
  assert.equal(ctx.config.launch.dsLightbar, 'dynamic')
  assert.equal(savedTitle.controller_speaker, 'on')
  assert.equal(savedTitle.controller_wanted_stars, 'on')
  assert.equal(savedTitle.controller_light_bar_jason, 'blue')
  assert.equal(savedTitle.controller_light_bar_lucia, 'magenta')
  assert.equal(savedTitle.controller_touchpad, 'map and swipes')
  assert.equal(savedTitle.controller_led_brightness, 'high')
  assert.equal(savedTitle.controller_touchpad_split, 'on')
  assert.ok(notices.length > 0)
  await setLanguage('en', null)
})
