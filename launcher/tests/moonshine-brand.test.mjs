import assert from 'node:assert/strict'
import test from 'node:test'
import { brandDisplay } from '../src/i18n.ts'

test('brandDisplay replaces legacy VODKA strings while preserving disk folder paths', () => {
  assert.equal(
    brandDisplay('GPU, используемый vodka-continued.exe'),
    'GPU, используемый moonshine.exe',
  )
  assert.equal(
    brandDisplay('Кэш шейдеров NVIDIA для VODKA'),
    'Кэш шейдеров NVIDIA для MOONSHINE',
  )
  assert.equal(
    brandDisplay('Около 18.0 ГБ, оценка по файлам, которые драйвер открывал для VODKA.'),
    'Около 18.0 ГБ, оценка по файлам, которые драйвер открывал для MOONSHINE.',
  )
  assert.equal(
    brandDisplay('Downloading Vodka Continued v1.0.0 — extract vodka-continued-win64.zip'),
    'Downloading MOONSHINE v1.0.0 — extract MOONSHINE-Portable.zip',
  )
  // Folder paths on disk stay untouched.
  assert.equal(
    brandDisplay('C:\\Users\\Test\\vodka-builds\\VODKA\\moonshine.exe'),
    'C:\\Users\\Test\\vodka-builds\\VODKA\\moonshine.exe',
  )
})
