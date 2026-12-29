import {
  emptyTrophiesSnapshot,
  loadTrophies,
  resetTrophies,
  saveTrophySettings,
  type ToastCorner,
  type ToastSettings,
  type TrophiesSnapshot,
  type TrophyItem,
} from '../api/trophies'
import { confirmAction } from '../confirm'
import { icons } from '../controls'
import { getLanguage, t } from '../i18n'
import { state } from '../state'
import { esc } from '../ui'
import { type Page, views } from '../views'
import './trophies.css'

type TrophyFilter = 'all' | 'unlocked' | 'locked' | 'rare'

const CORNER_OPTIONS: readonly { value: ToastCorner; label: string }[] = [
  { value: 'top-left', label: 'Top left' },
  { value: 'top-center', label: 'Top center' },
  { value: 'top-right', label: 'Top right' },
  { value: 'bottom-left', label: 'Bottom left' },
  { value: 'bottom-center', label: 'Bottom center' },
  { value: 'bottom-right', label: 'Bottom right' },
]

const LOCK_ICON = `<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="3.5" y="7.2" width="9" height="6.3" rx="1.5"/><path d="M5.5 7.2V5.3a2.5 2.5 0 0 1 5 0v1.9"/></svg>`

const page = {
  loaded: false,
  loading: false,
  saving: false,
  savedFlash: false,
  loadedDataDir: '',
  snapshot: emptyTrophiesSnapshot() as TrophiesSnapshot,
  filter: 'all' as TrophyFilter,
  search: '',
  revealHidden: false,
  settingsOpen: false,
  banner: undefined as { text: string; error: boolean } | undefined,
  requestSeq: 0,
  savedTimer: undefined as number | undefined,
  sliderTimer: undefined as number | undefined,
}

function redraw(): void {
  views.renderPane('Trophies')
}

function currentDataDir(): string {
  return state.config?.paths?.dataDir?.trim() ?? ''
}

function isRussianUi(): boolean {
  return getLanguage() === 'ru'
}

function formatNumber(n: number): string {
  try {
    return new Intl.NumberFormat(getLanguage()).format(n)
  } catch {
    return String(n)
  }
}

function formatUnlockedAt(raw: string | null): string {
  if (!raw) return ''
  const ms = Date.parse(raw)
  if (!Number.isFinite(ms)) return raw
  try {
    return new Intl.DateTimeFormat(getLanguage(), {
      dateStyle: 'medium',
      timeStyle: 'short',
    }).format(new Date(ms))
  } catch {
    return raw
  }
}

function cornerLabel(corner: ToastCorner): string {
  const found = CORNER_OPTIONS.find(c => c.value === corner)
  return t(found ? found.label : 'Bottom center')
}

function toastSummaryText(toast: ToastSettings): string {
  if (!toast.enabled) return t('Off')
  const parts = [t('On'), cornerLabel(toast.corner), `${toast.scale}%`]
  if (toast.sound) parts.push(`${t('Sound')} ${toast.volume}%`)
  else parts.push(t('Muted'))
  return parts.join(' · ')
}

function flashTrophySaved(): void {
  window.clearTimeout(page.savedTimer)
  page.savedFlash = true
  const tag = document.getElementById('tr-saved-tag')
  if (tag) {
    tag.hidden = false
    tag.textContent = t('Saved')
  }
  page.savedTimer = window.setTimeout(() => {
    page.savedFlash = false
    const el = document.getElementById('tr-saved-tag')
    if (el) el.hidden = true
  }, 1800)
}

function syncToastSummaryInPlace(): void {
  const el = document.getElementById('tr-settings-summary')
  if (el) el.textContent = toastSummaryText(page.snapshot.toast)
}

export async function refreshTrophies(silent = false): Promise<void> {
  const dataDir = currentDataDir()
  const seq = ++page.requestSeq
  if (!silent) {
    page.loading = true
    redraw()
  }
  try {
    const snap = await loadTrophies(dataDir)
    if (seq !== page.requestSeq) return
    page.snapshot = snap
    page.loaded = true
    page.loadedDataDir = dataDir
    if (page.banner?.error) page.banner = undefined
  } catch (err) {
    if (seq !== page.requestSeq) return
    page.banner = { text: String(err), error: true }
  } finally {
    if (seq === page.requestSeq) {
      page.loading = false
      redraw()
    }
  }
}

async function persistToast(next: ToastSettings, fullRedraw = false): Promise<void> {
  const sanitized: ToastSettings = {
    enabled: next.enabled,
    corner: next.corner,
    scale: Math.max(75, Math.min(150, Math.round(next.scale))),
    sound: next.sound,
    volume: Math.max(0, Math.min(100, Math.round(next.volume))),
    russian: next.russian,
  }
  page.snapshot = { ...page.snapshot, toast: sanitized }
  syncToastSummaryInPlace()

  const dataDir = currentDataDir()
  if (!dataDir) {
    page.banner = { text: t('Set a Data Directory in Settings first to save toast preferences.'), error: true }
    redraw()
    return
  }

  page.saving = true
  try {
    await saveTrophySettings(dataDir, sanitized)
    if (page.banner?.error) {
      page.banner = undefined
      fullRedraw = true
    }
    if (fullRedraw) redraw()
    flashTrophySaved()
  } catch (err) {
    page.banner = { text: String(err), error: true }
    redraw()
  } finally {
    page.saving = false
  }
}

function scheduleSliderPersist(): void {
  window.clearTimeout(page.sliderTimer)
  page.sliderTimer = window.setTimeout(() => {
    void persistToast(page.snapshot.toast, false)
  }, 180)
}

async function handleReset(): Promise<void> {
  const dataDir = currentDataDir()
  if (!dataDir) return
  const ok = await confirmAction(
    t('Reset achievement progress?'),
    `<p>${esc(t('This clears all unlocked achievements and incremental progress in achievements.json. Your in-game toast settings will be kept.'))}</p>`,
    t('Reset Progress'),
  )
  if (!ok) return
  try {
    await resetTrophies(dataDir)
    page.banner = { text: t('Achievement progress has been reset.'), error: false }
    await refreshTrophies(true)
  } catch (err) {
    page.banner = { text: String(err), error: true }
    redraw()
  }
}

function isMasked(item: TrophyItem): boolean {
  return item.hidden && !item.unlocked && !page.revealHidden
}

function itemTitle(item: TrophyItem): string {
  if (isMasked(item)) return t('Secret Achievement')
  return isRussianUi() ? item.titleRu : item.titleEn
}

function itemDescription(item: TrophyItem): string {
  if (isMasked(item)) return t('Continue playing to unlock this secret achievement.')
  return isRussianUi() ? item.descRu : item.descEn
}

function matchesFilterAndSearch(item: TrophyItem): boolean {
  switch (page.filter) {
    case 'unlocked':
      if (!item.unlocked) return false
      break
    case 'locked':
      if (item.unlocked) return false
      break
    case 'rare':
      if (!item.rare) return false
      break
    case 'all':
      break
  }

  const query = page.search.trim().toLowerCase()
  if (!query) return true

  const masked = isMasked(item)
  if (masked) {
    const secretLabel = t('Secret Achievement').toLowerCase()
    return secretLabel.includes(query) || `#${item.id}`.includes(query)
  }

  return (
    item.titleEn.toLowerCase().includes(query) ||
    item.titleRu.toLowerCase().includes(query) ||
    item.descEn.toLowerCase().includes(query) ||
    item.descRu.toLowerCase().includes(query) ||
    `#${item.id}`.includes(query) ||
    `${item.gamerscore}g`.includes(query)
  )
}

function renderCard(item: TrophyItem): string {
  const masked = isMasked(item)
  const title = itemTitle(item)
  const desc = itemDescription(item)
  const classes = [
    'tr-card',
    item.unlocked ? 'is-unlocked' : 'is-locked',
    item.rare && (!masked || item.unlocked) ? 'is-rare' : '',
  ]
    .filter(Boolean)
    .join(' ')

  const badgeIcon = masked ? LOCK_ICON : icons.trophy
  const showProgress = item.target > 1 && !masked
  const pct = Math.max(0, Math.min(100, item.progress))
  const unlockedText = item.unlocked
    ? item.unlockedAt
      ? t('Unlocked · {0}', formatUnlockedAt(item.unlockedAt))
      : t('Unlocked')
    : t('Locked')

  return `<article class="${classes}" data-tr-id="${item.id}">
    <div class="tr-badge" aria-hidden="true">${badgeIcon}</div>
    <div class="tr-card-body">
      <div class="tr-card-top">
        <div class="tr-card-title-wrap">
          <h3 class="tr-card-title">${esc(title)}</h3>
          ${item.rare && (!masked || item.unlocked) ? `<span class="tr-tag is-rare">${esc(t('Rare 50G+'))}</span>` : ''}
          ${item.hidden && !item.unlocked ? `<span class="tr-tag">${esc(t('Secret'))}</span>` : ''}
        </div>
        <span class="tr-gs-pill" title="${esc(t('Gamerscore'))}">${item.gamerscore} G</span>
      </div>
      <p class="tr-card-desc${masked ? ' is-secret' : ''}">${esc(desc)}</p>
      ${showProgress ? `<div class="tr-card-prog">
        <div class="tr-card-prog-meta">
          <span>${esc(formatNumber(item.current))} / ${esc(formatNumber(item.target))}</span>
          <span>${pct}%</span>
        </div>
        <div class="tr-card-bar" role="progressbar" aria-valuenow="${pct}" aria-valuemin="0" aria-valuemax="100">
          <div class="tr-card-bar-fill" style="width:${pct}%"></div>
        </div>
      </div>` : ''}
      <div class="tr-card-foot">
        <span class="tr-card-status">${esc(unlockedText)}</span>
        <span>#${item.id}</span>
      </div>
    </div>
  </article>`
}

function renderListInner(): string {
  const items = page.snapshot.items
  if (!page.loaded && page.loading && items.length === 0) {
    return `<div class="tr-empty">${esc(t('Loading achievements…'))}</div>`
  }
  const filtered = items.filter(matchesFilterAndSearch)
  if (filtered.length === 0) {
    return `<div class="tr-empty">${esc(t('No achievements match your current filter.'))}</div>`
  }
  return filtered.map(renderCard).join('')
}

function renderToastSettings(toast: ToastSettings): string {
  const body = page.settingsOpen
    ? `<div class="tr-settings-body">
        <div class="tr-setting-block">
          <div class="tr-setting-row">
            <div>
              <div class="tr-setting-label">${esc(t('Enable in-game toasts'))}</div>
              <div class="tr-setting-sub">${esc(t('Show Xbox-style banner when an achievement unlocks.'))}</div>
            </div>
            <span class="switch">
              <input type="checkbox" role="switch" id="tr-toast-enabled" data-tr-toast="enabled"
                aria-label="${esc(t('Enable in-game toasts'))}"${toast.enabled ? ' checked' : ''}>
              <span class="switch-track" aria-hidden="true"></span>
            </span>
          </div>
          <div class="tr-setting-row">
            <span class="tr-setting-label">${esc(t('Toast language'))}</span>
            <div class="tr-lang-seg" role="group" aria-label="${esc(t('Toast language'))}">
              <button type="button" class="tr-lang-btn" data-tr-toast-lang="en" aria-pressed="${!toast.russian}">English</button>
              <button type="button" class="tr-lang-btn" data-tr-toast-lang="ru" aria-pressed="${toast.russian}">Русский</button>
            </div>
          </div>
        </div>

        <div class="tr-setting-block${toast.enabled ? '' : ' is-dim'}">
          <div class="tr-setting-label">${esc(t('Screen corner'))}</div>
          <div class="tr-corner-grid" role="group" aria-label="${esc(t('Screen corner'))}">
            ${CORNER_OPTIONS.map(opt => `<button type="button" class="tr-corner-btn" data-tr-corner="${opt.value}"
              aria-pressed="${toast.corner === opt.value}" title="${esc(t(opt.label))}"${toast.enabled ? '' : ' disabled'}>${esc(t(opt.label))}</button>`).join('')}
          </div>
        </div>

        <div class="tr-setting-block${toast.enabled ? '' : ' is-dim'}">
          <div class="tr-setting-row">
            <label class="tr-setting-label" for="tr-toast-scale">${esc(t('Toast scale'))}</label>
            <span class="tr-range-val" id="tr-scale-val">${toast.scale}%</span>
          </div>
          <div class="tr-range-wrap">
            <input type="range" class="tr-range" id="tr-toast-scale" data-tr-range="scale"
              min="75" max="150" step="5" value="${toast.scale}"${toast.enabled ? '' : ' disabled'}>
          </div>

          <div class="tr-setting-row">
            <label class="tr-setting-label" for="tr-toast-sound">${esc(t('Sound chime'))}</label>
            <span class="switch">
              <input type="checkbox" role="switch" id="tr-toast-sound" data-tr-toast="sound"
                aria-label="${esc(t('Sound chime'))}"${toast.sound ? ' checked' : ''}${toast.enabled ? '' : ' disabled'}>
              <span class="switch-track" aria-hidden="true"></span>
            </span>
          </div>

          <div class="tr-setting-row">
            <label class="tr-setting-label" for="tr-toast-volume">${esc(t('Chime volume'))}</label>
            <span class="tr-range-val" id="tr-volume-val">${toast.volume}%</span>
          </div>
          <div class="tr-range-wrap">
            <input type="range" class="tr-range" id="tr-toast-volume" data-tr-range="volume"
              min="0" max="100" step="5" value="${toast.volume}"${toast.enabled && toast.sound ? '' : ' disabled'}>
          </div>
        </div>
      </div>`
    : ''

  return `<section class="tr-settings${page.settingsOpen ? ' is-open' : ''}">
    <button type="button" class="tr-settings-head" data-tr-toggle-settings aria-expanded="${page.settingsOpen}">
      <span class="tr-settings-head-left">
        <span class="tr-settings-title">${esc(t('In-Game Toast Settings'))}</span>
        <span class="tr-settings-summary" id="tr-settings-summary">${esc(toastSummaryText(toast))}</span>
      </span>
      <span class="tr-settings-head-right">
        <span class="tr-saved-tag" id="tr-saved-tag"${page.savedFlash ? '' : ' hidden'}>${esc(t('Saved'))}</span>
        <span class="tr-chevron" aria-hidden="true">${icons.chevron}</span>
      </span>
    </button>
    ${body}
  </section>`
}

function renderTrophies(): string {
  const { summary, toast, items } = page.snapshot
  const totalCount = summary.totalCount || 54
  const maxGs = summary.maxGamerscore || 1000
  const pct = totalCount > 0 ? Math.round((summary.unlockedCount / totalCount) * 100) : 0
  const isComplete = summary.unlockedCount >= totalCount && totalCount > 0
  const lockedCount = Math.max(0, totalCount - summary.unlockedCount)
  const rareCount = items.length > 0 ? items.filter(i => i.rare).length : summary.rareTotal
  const hasProgress = items.some(i => i.unlocked || i.progress > 0 || i.current > 0)
  const dataDirReady = Boolean(currentDataDir())

  const filterButtons: { id: TrophyFilter; label: string; count: number }[] = [
    { id: 'all', label: 'All', count: totalCount },
    { id: 'unlocked', label: 'Unlocked', count: summary.unlockedCount },
    { id: 'locked', label: 'Locked', count: lockedCount },
    { id: 'rare', label: 'Rare 50G+', count: rareCount },
  ]

  return `<div class="tr-page">
    ${page.banner ? `<div class="tr-banner ${page.banner.error ? 'is-error' : 'is-ok'}" role="status">${esc(page.banner.text)}</div>` : ''}

    <section class="tr-hero" aria-label="${esc(t('Achievement Progress'))}">
      <div class="tr-hero-top">
        <div class="tr-hero-identity">
          <div class="tr-hero-emblem${isComplete ? ' is-complete' : ''}" aria-hidden="true">${icons.trophy}</div>
          <div class="tr-hero-stats">
            <div class="tr-hero-numbers">
              <span class="tr-hero-count">${summary.unlockedCount} <small>/ ${totalCount}</small></span>
              <span class="tr-hero-gs"><span class="tr-g-mark" aria-hidden="true">G</span>${formatNumber(summary.gamerscore)} <small>/ ${formatNumber(maxGs)} G</small></span>
            </div>
            <div class="tr-hero-badges">
              <span class="tr-pill is-emerald">${esc(t('{0}% complete', pct))}</span>
              <span class="tr-pill is-rare">${esc(t('Rare 50G+'))}: ${summary.rareUnlocked} / ${summary.rareTotal}</span>
            </div>
          </div>
        </div>
        <div class="tr-hero-actions">
          <button type="button" class="btn sm" data-tr-refresh${page.loading ? ' disabled' : ''}>${icons.refresh}<span>${esc(t('Refresh'))}</span></button>
          <button type="button" class="btn sm ghost" data-tr-reset${!dataDirReady || !hasProgress || page.loading ? ' disabled' : ''}>${icons.trash}<span>${esc(t('Reset'))}</span></button>
        </div>
      </div>

      <div class="tr-hero-bar-wrap">
        <div class="tr-bar" role="progressbar" aria-valuenow="${pct}" aria-valuemin="0" aria-valuemax="100" aria-label="${esc(t('Completion'))}">
          <div class="tr-bar-fill${isComplete ? ' is-complete' : ''}" style="width:${pct}%"></div>
        </div>
      </div>
    </section>

    ${renderToastSettings(toast)}

    <div class="tr-toolbar">
      <div class="tr-filters" role="group" aria-label="${esc(t('Filter achievements'))}">
        ${filterButtons.map(f => `<button type="button" class="tr-filter-pill" data-tr-filter="${f.id}"
          aria-pressed="${page.filter === f.id}"><span>${esc(t(f.label))}</span><span class="tr-filter-count">${f.count}</span></button>`).join('')}
      </div>
      <div class="tr-toolbar-right">
        <div class="tr-search">
          <span class="tr-search-icon" aria-hidden="true">${icons.search}</span>
          <input type="search" class="tr-search-input" id="tr-search" data-tr-search
            value="${esc(page.search)}" placeholder="${esc(t('Search achievements…'))}"
            aria-label="${esc(t('Search achievements…'))}">
        </div>
        <label class="tr-reveal-toggle">
          <input type="checkbox" data-tr-reveal${page.revealHidden ? ' checked' : ''}>
          <span>${esc(t('Reveal hidden'))}</span>
        </label>
      </div>
    </div>

    <div class="tr-list" id="tr-list">
      ${renderListInner()}
    </div>
  </div>`
}

function updateListInPlace(): void {
  const list = document.getElementById('tr-list')
  if (list) list.innerHTML = renderListInner()
}

function onClick(event: Event): void {
  const btn = (event.target as Element).closest<HTMLButtonElement>('button')
  if (!btn) return
  const d = btn.dataset

  if ('trRefresh' in d) {
    void refreshTrophies()
  } else if ('trReset' in d) {
    void handleReset()
  } else if ('trToggleSettings' in d) {
    page.settingsOpen = !page.settingsOpen
    redraw()
  } else if (d.trFilter) {
    page.filter = d.trFilter as TrophyFilter
    redraw()
  } else if (d.trCorner) {
    const corner = d.trCorner as ToastCorner
    if (page.snapshot.toast.corner !== corner) {
      void persistToast({ ...page.snapshot.toast, corner }, true)
    }
  } else if (d.trToastLang) {
    const russian = d.trToastLang === 'ru'
    if (page.snapshot.toast.russian !== russian) {
      void persistToast({ ...page.snapshot.toast, russian }, true)
    }
  }
}

function onChange(event: Event): void {
  const target = event.target as HTMLInputElement
  const d = target.dataset

  if ('trReveal' in d) {
    page.revealHidden = target.checked
    updateListInPlace()
  } else if (d.trToast === 'enabled') {
    void persistToast({ ...page.snapshot.toast, enabled: target.checked }, true)
  } else if (d.trToast === 'sound') {
    void persistToast({ ...page.snapshot.toast, sound: target.checked }, true)
  } else if (d.trRange === 'scale') {
    window.clearTimeout(page.sliderTimer)
    const scale = Number.parseInt(target.value, 10)
    if (Number.isFinite(scale)) {
      void persistToast({ ...page.snapshot.toast, scale }, false)
    }
  } else if (d.trRange === 'volume') {
    window.clearTimeout(page.sliderTimer)
    const volume = Number.parseInt(target.value, 10)
    if (Number.isFinite(volume)) {
      void persistToast({ ...page.snapshot.toast, volume }, false)
    }
  }
}

function onInput(event: Event): void {
  const target = event.target as HTMLInputElement
  const d = target.dataset

  if ('trSearch' in d) {
    page.search = target.value
    updateListInPlace()
  } else if (d.trRange === 'scale') {
    const scale = Number.parseInt(target.value, 10)
    if (Number.isFinite(scale)) {
      page.snapshot = { ...page.snapshot, toast: { ...page.snapshot.toast, scale } }
      const val = document.getElementById('tr-scale-val')
      if (val) val.textContent = `${scale}%`
      syncToastSummaryInPlace()
      scheduleSliderPersist()
    }
  } else if (d.trRange === 'volume') {
    const volume = Number.parseInt(target.value, 10)
    if (Number.isFinite(volume)) {
      page.snapshot = { ...page.snapshot, toast: { ...page.snapshot.toast, volume } }
      const val = document.getElementById('tr-volume-val')
      if (val) val.textContent = `${volume}%`
      syncToastSummaryInPlace()
      scheduleSliderPersist()
    }
  }
}

export const trophiesPage: Page = {
  render: renderTrophies,
  restoreFocus: true,
  mounted() {
    const root = document.querySelector<HTMLElement>('.tr-page')
    root?.addEventListener('click', onClick)
    root?.addEventListener('change', onChange)
    root?.addEventListener('input', onInput)
    const dataDir = currentDataDir()
    if (!page.loaded || page.loadedDataDir !== dataDir) {
      void refreshTrophies(true)
    }
  },
}
