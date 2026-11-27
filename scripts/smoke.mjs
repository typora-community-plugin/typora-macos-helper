#!/usr/bin/env node
// End-to-end check without Typora: starts the helper (foreground and daemon),
// exercises the protocol over real loopback HTTP and shuts it down.
// Requires macOS.
//
//   node scripts/smoke.mjs ./zig-out/bin/typora-helper

import { spawn, spawnSync } from 'node:child_process'
import { createConnection } from 'node:net'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'

const binary = path.resolve(process.argv[2] ?? 'zig-out/bin/typora-helper')

function assert(condition, message) {
  if (!condition) throw new Error(message)
}

/**
 * Sends a hand-written request. `fetch` silently rewrites the `Host` header and
 * refuses some `Origin` values, so header-level guards must be tested over a
 * raw socket.
 */
function rawExchange(port, request, timeoutMs = 5000) {
  return new Promise((resolve, reject) => {
    const socket = createConnection({ host: '127.0.0.1', port })
    let data = ''
    socket.setTimeout(timeoutMs)
    socket.on('connect', () => socket.write(request))
    socket.on('data', chunk => { data += chunk })
    socket.on('end', () => resolve(data))
    // Some close sequences emit only `close`; the body is already collected.
    socket.on('close', () => resolve(data))
    socket.on('timeout', () => {
      socket.destroy()
      reject(new Error(`raw request timed out: ${request.split('\r\n')[0]}`))
    })
    socket.on('error', reject)
  })
}

function statusOf(response) {
  const match = /^HTTP\/1\.1 (\d{3})/.exec(response)
  return match ? Number(match[1]) : 0
}

function runtimePath(dataDir) {
  return path.join(dataDir, 'runtime.json')
}

async function waitForRuntime(dataDir, timeoutMs = 5000) {
  const deadline = Date.now() + timeoutMs
  while (Date.now() < deadline) {
    const file = runtimePath(dataDir)
    if (fs.existsSync(file)) {
      const text = fs.readFileSync(file, 'utf8')
      if (text.trim().endsWith('}')) {
        try {
          return JSON.parse(text)
        } catch {}
      }
    }
    await new Promise(resolve => setTimeout(resolve, 50))
  }
  throw new Error(`helper did not publish runtime.json in ${dataDir}`)
}

async function waitForGone(dataDir, timeoutMs = 5000) {
  const deadline = Date.now() + timeoutMs
  while (Date.now() < deadline) {
    if (!fs.existsSync(runtimePath(dataDir))) return
    await new Promise(resolve => setTimeout(resolve, 50))
  }
  throw new Error(`runtime.json was not removed from ${dataDir}`)
}

async function op(runtime, name, args) {
  const response = await fetch(`http://127.0.0.1:${runtime.port}/v1/op`, {
    method: 'POST',
    body: JSON.stringify({ token: runtime.token, op: name, args }),
  })
  const json = await response.json()
  assert(json.ok, `${name} failed: ${JSON.stringify(json)}`)
  return json.data
}

async function exercise(dataDir, runtime) {
  const health = await fetch(`http://127.0.0.1:${runtime.port}/v1/health`).then(r => r.json())
  assert(health.ok && health.data.protocol >= 1, 'health check failed')
  console.log('  · health ok')

  const badHost = await rawExchange(
    runtime.port,
    'GET /v1/health HTTP/1.1\r\nHost: evil.example\r\nConnection: close\r\n\r\n',
  )
  assert(statusOf(badHost) === 403, `expected 403 for a foreign host, got ${statusOf(badHost)}`)
  console.log('  · foreign host rejected')

  const pingBody = JSON.stringify({ token: runtime.token, op: 'ping' })
  const badOrigin = await rawExchange(
    runtime.port,
    `POST /v1/op HTTP/1.1\r\nHost: 127.0.0.1:${runtime.port}\r\n` +
      `Origin: http://evil.example\r\nContent-Length: ${Buffer.byteLength(pingBody)}\r\n` +
      `Connection: close\r\n\r\n${pingBody}`,
  )
  assert(statusOf(badOrigin) === 403, `expected 403 for a foreign origin, got ${statusOf(badOrigin)}`)

  const badTokenBody = JSON.stringify({ token: 'wrong', op: 'ping' })
  const unauthorised = await rawExchange(
    runtime.port,
    `POST /v1/op HTTP/1.1\r\nHost: 127.0.0.1:${runtime.port}\r\n` +
      `Content-Length: ${Buffer.byteLength(badTokenBody)}\r\nConnection: close\r\n\r\n${badTokenBody}`,
  )
  assert(statusOf(unauthorised) === 401, `expected 401 for a bad token, got ${statusOf(unauthorised)}`)

  await op(runtime, 'ping')
  await op(runtime, 'mkdir', { path: path.join(dataDir, 'nested/deep') })
  await op(runtime, 'writeText', { path: path.join(dataDir, 'a.txt'), text: 'hello' })
  await op(runtime, 'appendText', { path: path.join(dataDir, 'a.txt'), text: ' world' })

  const stat = await op(runtime, 'stat', { path: path.join(dataDir, 'a.txt') })
  assert(stat.exists && stat.isFile && stat.size === 11, `unexpected stat: ${JSON.stringify(stat)}`)

  const listed = await op(runtime, 'list', { path: dataDir })
  assert(listed.names.includes('a.txt'), 'a.txt missing from listing')

  await op(runtime, 'copy', {
    src: path.join(dataDir, 'a.txt'),
    dest: path.join(dataDir, 'nested/b.txt'),
  })
  await op(runtime, 'move', {
    src: path.join(dataDir, 'nested/b.txt'),
    dest: path.join(dataDir, 'nested/deep/c.txt'),
  })
  assert(
    fs.readFileSync(path.join(dataDir, 'nested/deep/c.txt'), 'utf8') === 'hello world',
    'copy/move corrupted content',
  )

  await op(runtime, 'remove', { path: path.join(dataDir, 'nested') })
  assert(!fs.existsSync(path.join(dataDir, 'nested')), 'remove left the directory behind')
}

async function foreground() {
  const dataDir = fs.mkdtempSync(path.join(os.tmpdir(), 'typora-helper-fg-'))
  const child = spawn(binary, ['serve', '--data-dir', dataDir, '--idle-timeout', '0'], {
    stdio: ['ignore', 'inherit', 'inherit'],
  })

  try {
    const runtime = await waitForRuntime(dataDir)
    await exercise(dataDir, runtime)

    await op(runtime, 'shutdown')
    await new Promise(resolve => child.once('exit', resolve))
    await waitForGone(dataDir)
  }
  finally {
    child.kill('SIGKILL')
    fs.rmSync(dataDir, { recursive: true, force: true })
  }
}

async function daemon() {
  const dataDir = fs.mkdtempSync(path.join(os.tmpdir(), 'typora-helper-daemon-'))

  try {
    // The parent must exit 0 only after the detached helper is ready.
    const result = spawnSync(binary, [
      'serve', '--daemon', '--data-dir', dataDir, '--idle-timeout', '10',
    ], { encoding: 'utf8' })

    assert(result.status === 0, `daemon spawn failed (${result.status}): ${result.stderr}`)

    const runtime = await waitForRuntime(dataDir)
    await exercise(dataDir, runtime)

    await op(runtime, 'shutdown')
    await waitForGone(dataDir)
  }
  finally {
    fs.rmSync(dataDir, { recursive: true, force: true })
  }
}

try {
  await foreground()
  await daemon()
  console.log('smoke test passed')
}
catch (error) {
  console.error(error.message)
  process.exit(1)
}
