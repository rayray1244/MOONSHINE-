import {
  connectRpServer,
  createRpResource,
  createRpServer,
  loadRpStore,
  localRpServerStatus,
  openRpServerFolder,
  pingRpServer,
  saveRpStore,
  sendRpServerCommand,
  startLocalRpServer,
  stopLocalRpServer,
  type LocalServerStatus,
  type PingResult,
  type RpStore,
} from '../api/rp'
import { isBusyProcess } from '../render'
import { state } from '../state'
import { esc } from '../ui'
import { type Page, views } from '../views'
import './servers.css'

const page = {
  loaded: false,
  store: {
    nickname: 'ViceRunner',
    lastAddress: '127.0.0.1:7777',
    lastToken: '',
    favorites: [],
    localServers: [],
  } as RpStore,
  syncMods: true,
  pingBusy: false,
  connectBusy: false,
  pingResult: undefined as PingResult | undefined,
  favPings: new Map<string, PingResult>(),
  hostStatus: {
    running: false,
    serverId: null,
    serverName: null,
    pid: null,
    logs: [],
  } as LocalServerStatus,
  newName: 'My Vice City RP',
  newGamemode: 'Freeroam RP',
  newPort: '7777',
  newHttpPort: '7778',
  newMaxPlayers: '32',
  newResourceName: '',
  newResourceAuthor: '',
  consoleCmd: '',
  banner: undefined as { text: string; error: boolean } | undefined,
}

let pollTimer: number | undefined

function redraw(): void {
  views.renderPane('Servers')
}

export async function refreshServers(): Promise<void> {
  try {
    const [store, hostStatus] = await Promise.all([loadRpStore(), localRpServerStatus()])
    page.store = store
    page.hostStatus = hostStatus
    page.loaded = true
  } catch (err) {
    page.banner = { text: String(err), error: true }
  }
  redraw()
}

async function pollHostStatus(): Promise<void> {
  try {
    page.hostStatus = await localRpServerStatus()
    if (state.tab === 'Servers') redraw()
  } catch {
    // Ignore transient poll errors while server is stopping.
  }
}

function ensurePoller(): void {
  if (pollTimer !== undefined) return
  pollTimer = window.setInterval(() => {
    if (state.tab !== 'Servers' && !page.hostStatus.running) {
      window.clearInterval(pollTimer)
      pollTimer = undefined
      return
    }
    if (page.hostStatus.running) void pollHostStatus()
  }, 1500)
}

async function persistStore(): Promise<void> {
  try {
    await saveRpStore(page.store)
  } catch (err) {
    page.banner = { text: String(err), error: true }
    redraw()
  }
}

async function handlePing(address: string, favId?: string): Promise<void> {
  page.pingBusy = true
  page.banner = undefined
  redraw()
  try {
    const res = await pingRpServer(address)
    if (favId) page.favPings.set(favId, res)
    else page.pingResult = res
  } catch (err) {
    page.banner = { text: String(err), error: true }
  } finally {
    page.pingBusy = false
    redraw()
  }
}

async function handleConnect(address: string, token: string, httpPort: number | null = null): Promise<void> {
  if (isBusyProcess()) {
    page.banner = { text: 'Close the running game or shader prep before joining an RP server.', error: true }
    redraw()
    return
  }
  page.connectBusy = true
  page.banner = { text: `Connecting to ${address} and syncing server mods...`, error: false }
  redraw()
  try {
    page.store.lastAddress = address
    page.store.lastToken = token
    await saveRpStore(page.store)
    const synced = await connectRpServer(
      state.config,
      address,
      page.store.nickname || 'ViceRunner',
      token,
      httpPort,
      page.syncMods,
    )
    if (synced) {
      page.banner = {
        text: `Launching into ${synced.serverName} — synced ${synced.filesChecked} resource file(s) (${synced.filesDownloaded} downloaded, ${synced.nativeModsCount} native mod(s)).`,
        error: false,
      }
    } else {
      page.banner = {
        text: `Launching MOONSHINE RP -> ${address} as ${page.store.nickname || 'ViceRunner'}.`,
        error: false,
      }
    }
  } catch (err) {
    page.banner = { text: String(err), error: true }
  } finally {
    page.connectBusy = false
    redraw()
  }
}

async function handleCreateServer(): Promise<void> {
  const port = Math.max(1024, Math.min(65535, Number(page.newPort) || 7777))
  const httpPort = Math.max(1024, Math.min(65535, Number(page.newHttpPort) || 7778))
  const maxPlayers = Math.max(2, Math.min(256, Number(page.newMaxPlayers) || 32))
  try {
    const [entry, updatedStore] = await createRpServer(
      page.newName.trim() || 'My Vice City RP',
      page.newGamemode.trim() || 'Freeroam RP',
      port,
      httpPort,
      maxPlayers,
    )
    page.store = updatedStore
    page.banner = {
      text: `Created RP server "${entry.name}" with starter base-rp resource at ${entry.dir}. Click Start to host!`,
      error: false,
    }
  } catch (err) {
    page.banner = { text: String(err), error: true }
  }
  redraw()
}

async function handleCreateResource(serverId: string): Promise<void> {
  const name = page.newResourceName.trim()
  if (!name) {
    page.banner = { text: 'Enter a resource name (e.g. police-job or drift-pack).', error: true }
    redraw()
    return
  }
  try {
    const dir = await createRpResource(
      serverId,
      name,
      page.newResourceAuthor.trim() || page.store.nickname || 'Community',
    )
    page.newResourceName = ''
    page.banner = {
      text: `Created mod resource "${name}" at ${dir}. Drop .dll/.asi/.luau mods into its client/ folder and click Reload Mods.`,
      error: false,
    }
  } catch (err) {
    page.banner = { text: String(err), error: true }
  }
  redraw()
}

function renderPingSummary(ping?: PingResult): string {
  if (!ping) return ''
  if (!ping.online || !ping.manifest) {
    return `<div class="rp-banner is-error">Offline / Unreachable: ${esc(ping.error ?? 'No response')}</div>`
  }
  const m = ping.manifest
  const resNames = m.resources.map(r => `${r.name} v${r.version} (${r.client_files.length} files)`).join(', ')
  return `<div class="rp-banner is-ok">
    <strong>${esc(m.server_name)}</strong> — ${esc(m.gamemode)} •
    <strong>${m.online_players}/${m.max_players}</strong> online •
    <strong>${ping.pingMs ?? 0} ms</strong> •
    Mod HTTP :${m.http_port}
    ${resNames ? `<div class="rp-row-meta">Resources: ${esc(resNames)}</div>` : ''}
  </div>`
}

function renderServers(): string {
  const busy = page.connectBusy || isBusyProcess()
  const runningId = page.hostStatus.running ? page.hostStatus.serverId : null

  const favoritesHtml = page.store.favorites.length === 0
    ? `<div class="rp-row-meta">No saved RP servers yet. Create a local server below or save a direct-connect address.</div>`
    : `<div class="rp-list">${page.store.favorites.map(fav => {
      const ping = page.favPings.get(fav.id)
      const statusBadge = ping
        ? (ping.online && ping.manifest
          ? `<span class="rp-pill is-live">${ping.manifest.online_players}/${ping.manifest.max_players} • ${ping.pingMs ?? 0} ms</span>`
          : `<span class="rp-pill">Offline</span>`)
        : ''
      return `<div class="rp-row">
        <div class="rp-row-main">
          <div class="rp-row-name">${esc(fav.name)} ${statusBadge}</div>
          <div class="rp-row-meta">${esc(fav.address)} • Mod HTTP :${fav.httpPort}</div>
        </div>
        <div class="rp-actions">
          <button class="btn sm" data-rp-ping-fav="${esc(fav.id)}">Ping</button>
          <button class="btn sm primary" data-rp-join-fav="${esc(fav.id)}" ${busy ? 'disabled' : ''}>Join</button>
          <button class="btn sm" data-rp-remove-fav="${esc(fav.id)}">Remove</button>
        </div>
      </div>`
    }).join('')}</div>`

  const localsHtml = page.store.localServers.length === 0
    ? `<div class="rp-row-meta">No local servers created yet. Fill the form above and click <strong>Create RP Server</strong> to scaffold one in under a second.</div>`
    : `<div class="rp-list">${page.store.localServers.map(srv => {
      const isLive = runningId === srv.id
      return `<div class="rp-row">
        <div class="rp-row-main">
          <div class="rp-row-name">
            ${esc(srv.name)}
            ${isLive ? `<span class="rp-pill is-live">LIVE (PID ${page.hostStatus.pid ?? ''})</span>` : `<span class="rp-pill">Stopped</span>`}
          </div>
          <div class="rp-row-meta">${esc(srv.gamemode)} • UDP :${srv.port} • Mod HTTP :${srv.httpPort} • Max ${srv.maxPlayers} players</div>
          <div class="rp-row-meta">${esc(srv.dir)}</div>
        </div>
        <div class="rp-actions">
          ${isLive
            ? `<button class="btn sm" data-rp-stop-host>Stop</button>`
            : `<button class="btn sm primary" data-rp-start-host="${esc(srv.id)}">Start Server</button>`}
          <button class="btn sm" data-rp-quick-join="${esc(srv.id)}" ${busy ? 'disabled' : ''}>Join Local</button>
          <button class="btn sm" data-rp-open-res="${esc(srv.id)}">Mods / Resources</button>
          <button class="btn sm" data-rp-open-dir="${esc(srv.id)}">Folder</button>
        </div>
      </div>`
    }).join('')}</div>`

  const firstLocalId = runningId ?? page.store.localServers[0]?.id ?? ''
  const consoleSection = (page.hostStatus.running || page.hostStatus.logs.length > 0)
    ? `<div class="rp-card">
      <div class="rp-card-head">
        <div>
          <h3 class="rp-card-title">Live Server Console ${page.hostStatus.serverName ? `— ${esc(page.hostStatus.serverName)}` : ''}</h3>
          <p class="rp-card-sub">Authoritative 20 Hz world clock, weather, traffic, and FiveM-style resource hot-reload.</p>
        </div>
        <div class="rp-actions">
          <button class="btn sm" data-rp-quick-cmd="reload" ${page.hostStatus.running ? '' : 'disabled'}>Reload Mods</button>
          <button class="btn sm" data-rp-quick-cmd="time 22 0" ${page.hostStatus.running ? '' : 'disabled'}>Night 22:00</button>
          <button class="btn sm" data-rp-quick-cmd="time 12 0" ${page.hostStatus.running ? '' : 'disabled'}>Noon 12:00</button>
          <button class="btn sm" data-rp-quick-cmd="players" ${page.hostStatus.running ? '' : 'disabled'}>Players</button>
          <button class="btn sm" data-rp-quick-cmd="status" ${page.hostStatus.running ? '' : 'disabled'}>Status</button>
        </div>
      </div>
      <div class="rp-console" id="rp-console-log">${esc(page.hostStatus.logs.join('\n') || 'Server console ready.')}</div>
      <div class="rp-inline-form">
        <input class="rp-input" data-rp-field="consoleCmd" value="${esc(page.consoleCmd)}" placeholder="Console command: weather 0 | time 18 30 | traffic 0.6 | say Hello | kick 1" ${page.hostStatus.running ? '' : 'disabled'}>
        <button class="btn sm primary" data-rp-send-cmd ${page.hostStatus.running ? '' : 'disabled'}>Send</button>
      </div>
    </div>`
    : ''

  return `<div class="rp-page">
    ${page.banner ? `<div class="rp-banner ${page.banner.error ? 'is-error' : 'is-ok'}">${esc(page.banner.text)}</div>` : ''}

    <div class="rp-card">
      <div class="rp-card-head">
        <div>
          <h3 class="rp-card-title">Connect to RP Server</h3>
          <p class="rp-card-sub">Host-side multiplayer bridge — syncs clock, weather, population, player telemetry, and SHA-256 server mods automatically.</p>
        </div>
      </div>
      <div class="rp-grid">
        <div class="rp-field">
          <label>RP Nickname</label>
          <input class="rp-input" data-rp-field="nickname" value="${esc(page.store.nickname)}" placeholder="ViceRunner" maxlength="24">
        </div>
        <div class="rp-field">
          <label>Server Address (host:port)</label>
          <input class="rp-input" data-rp-field="lastAddress" value="${esc(page.store.lastAddress)}" placeholder="127.0.0.1:7777">
        </div>
        <div class="rp-field">
          <label>Password / Token (optional)</label>
          <input class="rp-input" data-rp-field="lastToken" type="password" value="${esc(page.store.lastToken)}" placeholder="Optional">
        </div>
      </div>
      <div class="rp-actions">
        <button class="btn primary" data-rp-connect ${busy ? 'disabled' : ''}>${page.connectBusy ? 'Syncing & Launching…' : 'Connect & Play'}</button>
        <button class="btn" data-rp-ping ${page.pingBusy ? 'disabled' : ''}>${page.pingBusy ? 'Pinging…' : 'Ping Server'}</button>
        <button class="btn" data-rp-save-fav>Save to Favorites</button>
        <label class="rp-check">
          <input type="checkbox" data-rp-sync-mods ${page.syncMods ? 'checked' : ''}>
          Auto-sync server mods &amp; scripts (SHA-256)
        </label>
      </div>
      ${renderPingSummary(page.pingResult)}
    </div>

    <div class="rp-card">
      <div class="rp-card-head">
        <div>
          <h3 class="rp-card-title">Saved RP Servers</h3>
          <p class="rp-card-sub">Stored in rp-servers.json. Share your Radmin VPN / Tailscale / ZeroTier IP with friends for instant co-op RP.</p>
        </div>
      </div>
      ${favoritesHtml}
    </div>

    <div class="rp-card">
      <div class="rp-card-head">
        <div>
          <h3 class="rp-card-title">1-Click RP Server &amp; Modding Studio</h3>
          <p class="rp-card-sub">Create a dedicated GTA VI RP server with FiveM/alt:V-style modular resources (commands, events, zones, client .dll/.asi/.luau auto-sync).</p>
        </div>
      </div>
      <div class="rp-grid">
        <div class="rp-field">
          <label>Server Name</label>
          <input class="rp-input" data-rp-field="newName" value="${esc(page.newName)}" placeholder="My Vice City RP">
        </div>
        <div class="rp-field">
          <label>Gamemode</label>
          <input class="rp-input" data-rp-field="newGamemode" value="${esc(page.newGamemode)}" placeholder="Freeroam RP">
        </div>
        <div class="rp-field">
          <label>UDP Port</label>
          <input class="rp-input" data-rp-field="newPort" type="number" min="1024" max="65535" value="${esc(page.newPort)}">
        </div>
        <div class="rp-field">
          <label>Mod HTTP Port</label>
          <input class="rp-input" data-rp-field="newHttpPort" type="number" min="1024" max="65535" value="${esc(page.newHttpPort)}">
        </div>
        <div class="rp-field">
          <label>Max Players</label>
          <input class="rp-input" data-rp-field="newMaxPlayers" type="number" min="2" max="256" value="${esc(page.newMaxPlayers)}">
        </div>
      </div>
      <div class="rp-actions">
        <button class="btn primary" data-rp-create-server>Create RP Server</button>
      </div>
      ${localsHtml}
      ${firstLocalId ? `<div class="rp-inline-form">
        <input class="rp-input" data-rp-field="newResourceName" value="${esc(page.newResourceName)}" placeholder="New mod resource name (e.g. police-job, drift-cars)">
        <input class="rp-input" data-rp-field="newResourceAuthor" value="${esc(page.newResourceAuthor)}" placeholder="Author (optional)">
        <button class="btn sm" data-rp-create-resource="${esc(firstLocalId)}">+ Create Mod Resource</button>
      </div>` : ''}
    </div>

    ${consoleSection}
  </div>`
}

function onInput(event: Event): void {
  const target = event.target as HTMLInputElement
  const field = target.dataset.rpField
  if (!field) return
  switch (field) {
    case 'nickname': page.store.nickname = target.value; break
    case 'lastAddress': page.store.lastAddress = target.value; break
    case 'lastToken': page.store.lastToken = target.value; break
    case 'newName': page.newName = target.value; break
    case 'newGamemode': page.newGamemode = target.value; break
    case 'newPort': page.newPort = target.value; break
    case 'newHttpPort': page.newHttpPort = target.value; break
    case 'newMaxPlayers': page.newMaxPlayers = target.value; break
    case 'newResourceName': page.newResourceName = target.value; break
    case 'newResourceAuthor': page.newResourceAuthor = target.value; break
    case 'consoleCmd': page.consoleCmd = target.value; break
  }
}

function onChange(event: Event): void {
  const target = event.target as HTMLInputElement
  if ('rpSyncMods' in target.dataset) {
    page.syncMods = target.checked
  }
}

function onClick(event: Event): void {
  const btn = (event.target as Element).closest<HTMLElement>('button')
  if (!btn) return
  const d = btn.dataset

  if ('rpConnect' in d) {
    void handleConnect(page.store.lastAddress || '127.0.0.1:7777', page.store.lastToken || '')
  } else if ('rpPing' in d) {
    void handlePing(page.store.lastAddress || '127.0.0.1:7777')
  } else if ('rpSaveFav' in d) {
    const addr = (page.store.lastAddress || '127.0.0.1:7777').trim()
    const name = page.pingResult?.manifest?.server_name || addr
    const httpPort = page.pingResult?.manifest?.http_port ?? 7778
    if (!page.store.favorites.some(f => f.address === addr)) {
      page.store.favorites.push({
        id: `fav-${Date.now()}`,
        name,
        address: addr,
        httpPort,
        token: page.store.lastToken || '',
      })
      void persistStore()
      page.banner = { text: `Saved "${name}" to favorites.`, error: false }
      redraw()
    }
  } else if (d.rpPingFav) {
    const fav = page.store.favorites.find(f => f.id === d.rpPingFav)
    if (fav) void handlePing(fav.address, fav.id)
  } else if (d.rpJoinFav) {
    const fav = page.store.favorites.find(f => f.id === d.rpJoinFav)
    if (fav) void handleConnect(fav.address, fav.token, fav.httpPort)
  } else if (d.rpRemoveFav) {
    page.store.favorites = page.store.favorites.filter(f => f.id !== d.rpRemoveFav)
    void persistStore()
    redraw()
  } else if ('rpCreateServer' in d) {
    void handleCreateServer()
  } else if (d.rpStartHost) {
    const id = d.rpStartHost
    void startLocalRpServer(state.config.paths.larpExe, id).then(
      status => {
        page.hostStatus = status
        page.banner = { text: `Local RP server "${status.serverName ?? id}" is now running.`, error: false }
        ensurePoller()
        redraw()
      },
      err => {
        page.banner = { text: String(err), error: true }
        redraw()
      },
    )
  } else if ('rpStopHost' in d) {
    void stopLocalRpServer().then(status => {
      page.hostStatus = status
      page.banner = { text: 'Local RP server stopped.', error: false }
      redraw()
    })
  } else if (d.rpQuickJoin) {
    const srv = page.store.localServers.find(s => s.id === d.rpQuickJoin)
    if (srv) void handleConnect(`127.0.0.1:${srv.port}`, '', srv.httpPort)
  } else if (d.rpOpenRes) {
    void openRpServerFolder(d.rpOpenRes, true)
  } else if (d.rpOpenDir) {
    void openRpServerFolder(d.rpOpenDir, false)
  } else if (d.rpCreateResource) {
    void handleCreateResource(d.rpCreateResource)
  } else if (d.rpQuickCmd) {
    void sendRpServerCommand(d.rpQuickCmd).then(() => pollHostStatus(), err => {
      page.banner = { text: String(err), error: true }
      redraw()
    })
  } else if ('rpSendCmd' in d) {
    const cmd = page.consoleCmd.trim()
    if (!cmd) return
    page.consoleCmd = ''
    void sendRpServerCommand(cmd).then(() => pollHostStatus(), err => {
      page.banner = { text: String(err), error: true }
      redraw()
    })
  }
}

export const serversPage: Page = {
  render: renderServers,
  restoreFocus: true,
  mounted() {
    const root = document.querySelector<HTMLElement>('.rp-page')
    root?.addEventListener('click', onClick)
    root?.addEventListener('input', onInput)
    root?.addEventListener('change', onChange)
    const logEl = document.getElementById('rp-console-log')
    if (logEl) logEl.scrollTop = logEl.scrollHeight
    if (!page.loaded) void refreshServers()
    ensurePoller()
  },
}
