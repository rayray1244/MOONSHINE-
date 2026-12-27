import { invoke, isTauri } from '@tauri-apps/api/core'
import type { Config } from '../types'

export interface SavedServer {
  id: string
  name: string
  address: string
  httpPort: number
  token: string
}

export interface LocalServerEntry {
  id: string
  name: string
  dir: string
  port: number
  httpPort: number
  maxPlayers: number
  gamemode: string
}

export interface RpStore {
  nickname: string
  lastAddress: string
  lastToken: string
  favorites: SavedServer[]
  localServers: LocalServerEntry[]
}

export interface LocalServerStatus {
  running: boolean
  serverId: string | null
  serverName: string | null
  pid: number | null
  logs: string[]
}

export interface RemoteResourceFile {
  resource: string
  rel_path: string
  sha256: string
  size: number
  kind: string
}

export interface RemoteResourceSummary {
  name: string
  version: string
  author: string
  description: string
  client_files: RemoteResourceFile[]
  commands: string[]
}

export interface RemoteServerManifest {
  server_name: string
  description: string
  gamemode: string
  proto_version: number
  build_hash: string
  max_players: number
  online_players: number
  http_port: number
  password_required: boolean
  resources: RemoteResourceSummary[]
}

export interface PingResult {
  online: boolean
  pingMs: number | null
  manifest: RemoteServerManifest | null
  error: string | null
}

export interface SyncResult {
  serverName: string
  modsDir: string
  filesChecked: number
  filesDownloaded: number
  nativeModsCount: number
}

export async function loadRpStore(): Promise<RpStore> {
  if (!isTauri()) {
    return {
      nickname: 'ViceRunner',
      lastAddress: '127.0.0.1:7777',
      lastToken: '',
      favorites: [],
      localServers: [],
    }
  }
  return invoke<RpStore>('rp_load_store')
}

export async function saveRpStore(store: RpStore): Promise<void> {
  if (!isTauri()) return
  await invoke<void>('rp_save_store', { store })
}

export async function pingRpServer(address: string): Promise<PingResult> {
  if (!isTauri()) {
    return { online: false, pingMs: null, manifest: null, error: 'Tauri backend unavailable' }
  }
  return invoke<PingResult>('rp_ping_server', { address })
}

export async function createRpServer(
  name: string,
  gamemode: string,
  port: number,
  httpPort: number,
  maxPlayers: number,
): Promise<[LocalServerEntry, RpStore]> {
  return invoke<[LocalServerEntry, RpStore]>('rp_create_server', {
    name,
    gamemode,
    port,
    httpPort,
    maxPlayers,
  })
}

export async function createRpResource(
  serverId: string,
  name: string,
  author: string,
): Promise<string> {
  return invoke<string>('rp_create_resource', { serverId, name, author })
}

export async function startLocalRpServer(
  larpExe: string,
  serverId: string,
): Promise<LocalServerStatus> {
  return invoke<LocalServerStatus>('rp_start_local_server', { larpExe, serverId })
}

export async function stopLocalRpServer(): Promise<LocalServerStatus> {
  return invoke<LocalServerStatus>('rp_stop_local_server')
}

export async function sendRpServerCommand(command: string): Promise<void> {
  await invoke<void>('rp_send_server_command', { command })
}

export async function localRpServerStatus(): Promise<LocalServerStatus> {
  if (!isTauri()) {
    return { running: false, serverId: null, serverName: null, pid: null, logs: [] }
  }
  return invoke<LocalServerStatus>('rp_local_server_status')
}

export async function openRpServerFolder(serverId: string, resources: boolean): Promise<void> {
  await invoke<void>('rp_open_server_folder', { serverId, resources })
}

export async function connectRpServer(
  config: Config,
  address: string,
  nickname: string,
  token: string,
  httpPort: number | null,
  syncMods: boolean,
): Promise<SyncResult | null> {
  return invoke<SyncResult | null>('rp_connect', {
    config,
    address,
    nickname,
    token,
    httpPort,
    syncMods,
  })
}
