import { EventEmitter } from 'node:events'
import { PassThrough } from 'node:stream'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

import { SurrenderOcrExecutor } from './ocr-executor'

const spawnMock = vi.hoisted(() => vi.fn())
vi.mock('node:child_process', () => ({ spawn: spawnMock }))
vi.mock('./ocr-worker.ps1?raw', () => ({ default: '# large worker fixture\n'.repeat(2000) }))

const regions = {
  chat: { x: 0, y: 50, width: 50, height: 50 },
  panel: { x: 50, y: 50, width: 50, height: 50 }
}

describe.runIf(process.platform === 'win32')('Windows OCR worker protocol', () => {
  let executor: SurrenderOcrExecutor
  let child: EventEmitter & {
    stdin: PassThrough
    stdout: PassThrough
    stderr: PassThrough
    exitCode: number | null
    kill: ReturnType<typeof vi.fn>
  }
  let writes: string[]

  beforeEach(() => {
    vi.useFakeTimers()
    writes = []
    child = Object.assign(new EventEmitter(), {
      stdin: new PassThrough(),
      stdout: new PassThrough(),
      stderr: new PassThrough(),
      exitCode: null,
      kill: vi.fn()
    })
    child.stdin.on('data', (data) => writes.push(String(data)))
    spawnMock.mockReset().mockReturnValue(child)
    executor = new SurrenderOcrExecutor()
  })

  afterEach(() => {
    executor.dispose()
    child.emit('exit', 0)
    child.stdout.destroy()
    child.stderr.destroy()
    vi.useRealTimers()
  })

  async function ready() {
    const started = executor.start()
    child.stdout.write('{"type":"ready"}\n')
    await started
  }

  it('boots a large bundled script over stdin using a short hidden-process command', async () => {
    await ready()
    const [, args, options] = spawnMock.mock.calls[0]
    expect(args.join(' ').length).toBeLessThan(1000)
    expect(options.windowsHide).toBe(true)
    expect(writes).toHaveLength(1)
    // The payload exceeds the Windows command-line limit; it travels in the pipe instead.
    expect(writes[0].length).toBeGreaterThan(32767)
    expect(Buffer.from(writes[0].trim(), 'base64').toString('utf16le').length).toBeGreaterThan(
      10000
    )
  })

  it('sends one paired request and returns both texts, ignoring stale responses', async () => {
    await ready()
    const scanned = executor.scan(regions)
    const request = JSON.parse(writes[1])
    expect(request).toEqual({ id: 1, regions })
    await expect(executor.scan(regions)).rejects.toMatchObject({ code: 'ocr-scan-failed' })
    child.stdout.write('{"type":"result","id":0,"panelText":"old"}\n')
    child.stdout.write(
      '{"type":"result","id":1,"chatText":"军团同意投降","panelText":"你选择是","durationMs":45,"skipped":false}\n'
    )
    await expect(scanned).resolves.toEqual({
      chatText: '军团同意投降',
      panelText: '你选择是',
      durationMs: 45,
      skipped: false
    })
    expect(writes).toHaveLength(2)
  })

  it('disposes an unresponsive worker instead of queuing later frames', async () => {
    await ready()
    const scanned = executor.scan(regions)
    const rejected = expect(scanned).rejects.toMatchObject({ code: 'ocr-timeout' })
    await vi.advanceTimersByTimeAsync(3000)
    await rejected
    expect(child.kill).toHaveBeenCalledOnce()
    await expect(executor.scan(regions)).rejects.toMatchObject({ code: 'ocr-worker-exited' })
  })

  it('rejects an in-flight frame when the worker exits', async () => {
    await ready()
    const scanned = executor.scan(regions)
    child.exitCode = 1
    child.emit('exit', 1)
    await expect(scanned).rejects.toMatchObject({ code: 'ocr-worker-exited' })
  })
})
