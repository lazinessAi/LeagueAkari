// Runtime verification: no key presses and no League Client API mutations.
// node <this-file> [--vote|--selection|--no-vote|--pair] [--repeat=20] [--profile] <screenshot.png> ...
import assert from 'node:assert/strict'
import { spawn } from 'node:child_process'
import { readFile } from 'node:fs/promises'
import { join } from 'node:path'
import { createInterface } from 'node:readline'

if (process.platform !== 'win32') throw new Error('Windows OCR requires Windows')
const rejectVote = process.argv.includes('--no-vote')
const selection = process.argv.includes('--selection')
const pair = process.argv.includes('--pair')
const profile = process.argv.includes('--profile')
const repeat = Number(process.argv.find((arg) => arg.startsWith('--repeat='))?.split('=')[1] ?? 1)
if (!Number.isInteger(repeat) || repeat < 1 || repeat > 1000) {
  throw new Error('--repeat must be an integer between 1 and 1000')
}
const vote = process.argv.includes('--vote') || rejectVote || selection
const paths = process.argv
  .slice(2)
  .filter(
    (arg) =>
      !['--vote', '--no-vote', '--selection', '--pair', '--profile'].includes(arg) &&
      !arg.startsWith('--repeat=')
  )
if (!paths.length) throw new Error('Pass at least one surrender announcement screenshot')
const script = await readFile(new URL('./ocr-worker.ps1', import.meta.url), 'utf8')
const images = await Promise.all(
  paths.map(async (path) => (await readFile(path)).toString('base64'))
)
const child = spawn(
  join(process.env.SystemRoot || 'C:\\Windows', 'System32/WindowsPowerShell/v1.0/powershell.exe'),
  [
    '-NoProfile',
    '-NonInteractive',
    '-Command',
    '& ([ScriptBlock]::Create([Text.Encoding]::Unicode.GetString([Convert]::FromBase64String([Console]::ReadLine()))))'
  ],
  { windowsHide: true, stdio: 'pipe' }
)
child.stderr.resume()
child.stdin.write(Buffer.from(script, 'utf16le').toString('base64') + '\n')
const lines = createInterface({ input: child.stdout })
const expected = images.length * repeat
const timeout = setTimeout(() => child.kill(), Math.max(20000, expected * 3000))
let sequence = 0
let completed = 0
const durations = paths.map(() => [])
try {
  for await (const line of lines) {
    const result = JSON.parse(line)
    assert.notEqual(result.type, 'error', result.error)
    if (result.type === 'result') {
      assert.equal(result.id, sequence)
      assert.equal(result.skipped, false)
      const normalize = (text) => text.normalize('NFKC').replace(/[\s\p{P}\p{Cf}]/gu, '')
      if (pair || !vote) {
        assert.match(normalize(result.chatText), /军团同意投降/u)
      }
      if (pair || vote) {
        const panel = normalize(result.panelText)
        if (selection) {
          assert.match(panel, /你选择/u)
        } else if (rejectVote) {
          assert.doesNotMatch(panel, /发起投[降的]/u)
        } else {
          assert.match(panel, /发起投[降的]/u)
        }
      }
      completed++
      durations[(sequence - 1) % paths.length].push(result.durationMs)
      if (repeat === 1) {
        console.log(
          `Screenshot ${sequence}: ${pair ? 'paired regions' : vote ? 'vote panel' : 'announcement'} recognized in ${result.durationMs} ms`
        )
      }
      if (profile && sequence > expected - images.length) console.log(result.timings)
    }
    if (sequence === expected) {
      child.stdin.end()
    } else {
      child.stdin.write(
        JSON.stringify({
          id: ++sequence,
          image: images[(sequence - 1) % images.length],
          profile,
          regions: pair
            ? {
                chat: { x: 0, y: 50, width: 50, height: 50 },
                panel: { x: 50, y: 50, width: 50, height: 50 }
              }
            : {
                chat: { x: 0, y: 0, width: 100, height: 100 },
                panel: { x: 0, y: 0, width: 100, height: 100 }
              }
        }) + '\n'
      )
    }
  }
  assert.equal(sequence, expected)
  assert.equal(completed, expected)
  assert.equal(child.exitCode === null || child.exitCode === 0, true)
  if (repeat > 1) {
    durations.forEach((values, index) => {
      const warm = values.slice(1).sort((a, b) => a - b)
      const percentile = (p) => warm[Math.ceil(warm.length * p) - 1]
      console.log(
        `Screenshot ${index + 1}: ${values.length} checks passed; first ${values[0]} ms; warm median ${percentile(0.5)} ms, p95 ${percentile(0.95)} ms, max ${warm.at(-1)} ms`
      )
    })
  }
} finally {
  clearTimeout(timeout)
  lines.close()
  child.kill()
}
