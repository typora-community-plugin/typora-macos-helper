#!/usr/bin/env node

// Builds both macOS architectures and writes deterministic release archives.
//
//   node scripts/release.mjs --version 0.1.0 [--out dist]
//
// Determinism matters: the Homebrew formula pins a sha256, and CI recomputes it
// on every release. Archives are built by hand (ustar + gzip) so that mtimes,
// uids and gids never end up in the checksum.

import { execFileSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import fs from 'node:fs'
import path from 'node:path'
import { fileURLToPath } from 'node:url'
import zlib from 'node:zlib'

const ROOT = fileURLToPath(new URL('..', import.meta.url))

const TARGETS = [
  { target: 'aarch64-macos', arch: 'arm64' },
  { target: 'x86_64-macos', arch: 'x64' },
]

function parseArgs(argv) {
  const options = { version: '', out: path.join(ROOT, 'dist') }

  for (let i = 0; i < argv.length; i += 1) {
    if (argv[i] === '--version') options.version = argv[++i]
    else if (argv[i] === '--out') options.out = path.resolve(argv[++i])
    else throw new Error(`unknown argument: ${argv[i]}`)
  }

  if (!/^\d+\.\d+\.\d+/.test(options.version)) {
    throw new Error('--version <semver> is required')
  }

  return options
}

function octal(value, width) {
  return `${value.toString(8).padStart(width - 1, '0')}\0`
}

/** Minimal ustar entry with fixed metadata. */
function tarHeader(name, size, mode) {
  const header = Buffer.alloc(512)

  header.write(name, 0, 100, 'utf8')
  header.write(octal(mode, 8), 100, 8, 'ascii')
  header.write(octal(0, 8), 108, 8, 'ascii')
  header.write(octal(0, 8), 116, 8, 'ascii')
  header.write(octal(size, 12), 124, 12, 'ascii')
  header.write(octal(0, 12), 136, 12, 'ascii')
  header.write('        ', 148, 8, 'ascii')
  header.write('0', 156, 1, 'ascii')
  header.write('ustar\0', 257, 6, 'ascii')
  header.write('00', 263, 2, 'ascii')
  header.write('root', 265, 32, 'ascii')
  header.write('wheel', 297, 32, 'ascii')

  let checksum = 0
  for (const byte of header) checksum += byte
  header.write(`${checksum.toString(8).padStart(6, '0')}\0 `, 148, 8, 'ascii')

  return header
}

function tarGz(name, content, mode = 0o755) {
  const padding = Buffer.alloc((512 - (content.length % 512)) % 512)
  const tar = Buffer.concat([tarHeader(name, content.length, mode), content, padding, Buffer.alloc(1024)])
  const archive = zlib.gzipSync(tar, { level: 9 })

  // zlib stamps a platform-specific OS byte (0x0a on Windows, 0x03 on Unix),
  // which would make the sha256 depend on the build host. 0xff means "unknown".
  archive[9] = 0xff

  return archive
}

function sha256(buffer) {
  return createHash('sha256').update(buffer).digest('hex')
}

function build(target, prefix) {
  execFileSync('zig', [
    'build',
    '-Drelease=true',
    `-Dtarget=${target}`,
    '--prefix',
    prefix,
  ], { cwd: ROOT, stdio: 'inherit' })

  return fs.readFileSync(path.join(prefix, 'bin', 'typora-helper'))
}

function main() {
  const options = parseArgs(process.argv.slice(2))
  const outDir = path.join(options.out, `v${options.version}`)
  fs.rmSync(outDir, { recursive: true, force: true })
  fs.mkdirSync(outDir, { recursive: true })

  const sums = []

  for (const { target, arch } of TARGETS) {
    const prefix = path.join(ROOT, 'zig-out', target)
    const binary = build(target, prefix)

    const archiveName = `typora-helper-${options.version}-darwin-${arch}.tar.gz`
    const archive = tarGz('typora-helper', binary)
    fs.writeFileSync(path.join(outDir, archiveName), archive)

    const digest = sha256(archive)
    sums.push(`${digest}  ${archiveName}`)
    console.log(`${archiveName}  ${digest}  (${binary.length} bytes binary)`)
  }

  fs.writeFileSync(path.join(outDir, 'SHA256SUMS'), `${sums.join('\n')}\n`)

  renderFormula(options.version, outDir)
}

function renderFormula(version, outDir) {
  const template = fs.readFileSync(path.join(ROOT, 'homebrew', 'typora-helper.rb'), 'utf8')

  const digestFor = (arch) => {
    const file = path.join(outDir, `typora-helper-${version}-darwin-${arch}.tar.gz`)
    return sha256(fs.readFileSync(file))
  }

  const rendered = template
    .replaceAll('{{VERSION}}', version)
    .replaceAll('{{SHA256_ARM64}}', digestFor('arm64'))
    .replaceAll('{{SHA256_X64}}', digestFor('x64'))

  fs.writeFileSync(path.join(outDir, 'typora-helper.rb'), rendered)
  console.log(`formula: ${path.join(outDir, 'typora-helper.rb')}`)
}

main()
