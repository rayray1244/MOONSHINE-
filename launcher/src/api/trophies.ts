import { invoke, isTauri } from '@tauri-apps/api/core'

export type ToastCorner =
  | 'bottom-center'
  | 'bottom-right'
  | 'bottom-left'
  | 'top-right'
  | 'top-left'
  | 'top-center'

export interface ToastSettings {
  enabled: boolean
  corner: ToastCorner
  scale: number
  sound: boolean
  volume: number
  russian: boolean
}

export interface TrophyItem {
  id: number
  hash: number
  titleEn: string
  titleRu: string
  descEn: string
  descRu: string
  gamerscore: number
  rare: boolean
  hidden: boolean
  target: number
  current: number
  progress: number
  unlocked: boolean
  unlockedAt: string | null
}

export interface TrophiesSummary {
  unlockedCount: number
  totalCount: number
  gamerscore: number
  maxGamerscore: number
  rareUnlocked: number
  rareTotal: number
}

export interface TrophiesSnapshot {
  storePath: string
  toast: ToastSettings
  summary: TrophiesSummary
  items: TrophyItem[]
}

export const DEFAULT_TOAST_SETTINGS: ToastSettings = {
  enabled: true,
  corner: 'bottom-center',
  scale: 100,
  sound: true,
  volume: 80,
  russian: false,
}

export function emptyTrophiesSnapshot(): TrophiesSnapshot {
  return {
    storePath: '',
    toast: { ...DEFAULT_TOAST_SETTINGS },
    summary: {
      unlockedCount: 0,
      totalCount: 54,
      gamerscore: 0,
      maxGamerscore: 1000,
      rareUnlocked: 0,
      rareTotal: 6,
    },
    items: [],
  }
}

export async function loadTrophies(dataDir: string): Promise<TrophiesSnapshot> {
  if (!isTauri()) {
    return emptyTrophiesSnapshot()
  }
  return invoke<TrophiesSnapshot>('load_trophies', { dataDir })
}

export async function saveTrophySettings(dataDir: string, toast: ToastSettings): Promise<void> {
  if (!isTauri()) return
  await invoke<void>('save_trophy_settings', { dataDir, toast })
}

export async function resetTrophies(dataDir: string): Promise<void> {
  if (!isTauri()) return
  await invoke<void>('reset_trophies', { dataDir })
}
