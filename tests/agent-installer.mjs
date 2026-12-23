import assert from 'node:assert/strict'
import { spawn, spawnSync } from 'node:child_process'
import { createHash, generateKeyPairSync, sign } from 'node:crypto'
import { createServer } from 'node:http'
import { chmod, mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises'
import { existsSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'

const installerPath = resolve('installers/agent/install.sh')
const testRoot = await mkdtemp(join(tmpdir(), 'tegra-agent-test-'))
const fakeBin = join(testRoot, 'bin')
const callsPath = join(testRoot, 'install-calls.txt')

const { privateKey, publicKey } = generateKeyPairSync('ed25519')
const publicKeyPem = publicKey.export({ type: 'spki', format: 'pem' }).toString().trim()
const { privateKey: otherKey } = generateKeyPairSync('ed25519')

const sha256 = (body) => createHash('sha256').update(body).digest('hex')
const signSums = (sums, key = privateKey) =>
  sign(null, Buffer.concat([Buffer.from('TEGRA_SHA256SUMS_V1\0', 'utf8'), Buffer.from(sums, 'utf8')]), key)
    .toString('base64url')

async function makeArchive(tag) {
  const dir = join(testRoot, `archive-${tag}`)
  await mkdir(dir, { recursive: true })
  // The fake release installer records what it was called with.
  await writeFile(join(dir, 'install.sh'), `#!/bin/sh\nprintf '%s\\n' "${tag}" "$@" >> "$TEGRA_TEST_CALLS"\n`)
  // Relative paths only: a drive letter reads as a remote host to GNU tar on Windows.
  const res = spawnSync('tar', ['-czf', 'archive.tar.gz', 'install.sh'], { cwd: dir })
  assert.equal(res.status, 0, String(res.stderr))
  return readFile(join(dir, 'archive.tar.gz'))
}

const releases = new Map()
async function addRelease(tag, { tamperArchive = false, wrongKey = false, noArchive = false } = {}) {
  const archive = await makeArchive(tag)
  const sums = `${sha256(Buffer.from('bin'))}  tegrad-linux-x64\n${sha256(archive)}  tegrad-install.tar.gz\n`
  const files = new Map([
    ['SHA256SUMS', Buffer.from(sums)],
    ['SHA256SUMS.sig', Buffer.from(`${signSums(sums, wrongKey ? otherKey : privateKey)}\n`)],
  ])
  if (!noArchive) {
    files.set('tegrad-install.tar.gz', tamperArchive ? Buffer.concat([archive, Buffer.from('x')]) : archive)
  }
  releases.set(tag, files)
}

await addRelease('v1.1.0-nightly.202612010600')
await addRelease('v1.1.0-beta.2')
await addRelease('v1.0.1')
await addRelease('v1.0.0')
await addRelease('v0.9.0', { tamperArchive: true })
await addRelease('v0.8.0', { wrongKey: true })
await addRelease('v0.7.0', { noArchive: true })

const listed = ['v1.1.0-nightly.202612010600', 'v1.1.0-beta.2', 'v1.0.1', 'v1.0.0']
const manifests = new Map()
let apiLimited = false
let apiCalls = 0
const server = createServer((req, res) => {
  const url = new URL(req.url, 'http://localhost')
  if (url.pathname.startsWith('/api/')) {
    apiCalls += 1
    if (apiLimited) {
      res.statusCode = 403
      return res.end('rate limit exceeded')
    }
  }
  if (manifests.has(url.pathname)) {
    return res.end(JSON.stringify({ v: 1, tag: manifests.get(url.pathname) }, null, 2))
  }
  if (url.pathname === '/api/releases/latest') {
    res.setHeader('Content-Type', 'application/json')
    return res.end(JSON.stringify({ tag_name: 'v1.0.1', name: 'v1.0.1' }, null, 2))
  }
  if (url.pathname === '/api/releases') {
    res.setHeader('Content-Type', 'application/json')
    return res.end(JSON.stringify(listed.map((tag) => ({ tag_name: tag, prerelease: tag.includes('-') })), null, 2))
  }
  const match = url.pathname.match(/^\/download\/([^/]+)\/([^/]+)$/)
  const body = match ? releases.get(match[1])?.get(match[2]) : undefined
  if (!body) {
    res.statusCode = 404
    return res.end('not found')
  }
  res.end(body)
})
await new Promise((done) => server.listen(0, '127.0.0.1', done))
const base = `http://127.0.0.1:${server.address().port}`

await mkdir(fakeBin, { recursive: true })
const fakes = {
  uname: `#!/bin/sh\ncase "$1" in -s) echo Linux ;; -m) echo x86_64 ;; *) echo Linux ;; esac\n`,
  id: `#!/bin/sh\necho 1000\n`,
  sudo: `#!/bin/sh\nprintf '%s\\n' sudo >> "$TEGRA_TEST_CALLS"\nexec "$@"\n`,
}
for (const [name, body] of Object.entries(fakes)) {
  await writeFile(join(fakeBin, name), body)
  await chmod(join(fakeBin, name), 0o755)
}

const pathSep = process.platform === 'win32' ? ';' : ':'
function run(args) {
  return new Promise((done) => {
    const child = spawn('sh', [installerPath.replace(/\\/g, '/'), ...args], {
      env: {
        ...process.env,
        PATH: `${fakeBin}${pathSep}${process.env.PATH}`,
        TEGRA_ALLOW_INSECURE_TEST_URLS: '1',
        TEGRA_AGENT_RELEASES_API_URL: `${base}/api`,
        TEGRA_AGENT_DOWNLOAD_BASE_URL: `${base}/download`,
        TEGRA_AGENT_TEST_PUBLIC_KEY_PEM: publicKeyPem,
        TEGRA_TEST_CALLS: callsPath.replace(/\\/g, '/'),
      },
      stdio: ['ignore', 'pipe', 'pipe'],
    })
    let stdout = ''
    let stderr = ''
    child.stdout.on('data', (d) => { stdout += d })
    child.stderr.on('data', (d) => { stderr += d })
    child.on('close', (code) => done({ code, stdout, stderr }))
  })
}

async function takeCalls() {
  if (!existsSync(callsPath)) return []
  const lines = (await readFile(callsPath, 'utf8')).split('\n').filter(Boolean)
  await rm(callsPath)
  return lines
}

try {
  // Stable: newest stable tag, through sudo, options passed on intact (spaces and quotes too).
  let result = await run(['--allow-lan', '192.168.1.0/24', "--api-url=https://x.test/it's here"])
  assert.equal(result.code, 0, result.stderr)
  assert.deepEqual(await takeCalls(), [
    'sudo',
    'v1.0.1',
    '--version',
    'v1.0.1',
    '--allow-lan',
    '192.168.1.0/24',
    "--api-url=https://x.test/it's here",
  ])

  // Channels pick the newest tag of their own kind.
  result = await run(['--beta'])
  assert.equal(result.code, 0, result.stderr)
  assert.deepEqual((await takeCalls()).slice(1, 4), ['v1.1.0-beta.2', '--version', 'v1.1.0-beta.2'])

  result = await run(['--channel', 'nightly'])
  assert.equal(result.code, 0, result.stderr)
  assert.equal((await takeCalls())[1], 'v1.1.0-nightly.202612010600')

  // With channel manifests published, GitHub's rate-limited API is not needed at all.
  apiLimited = true
  apiCalls = 0
  manifests.set('/latest/download/stable.json', 'v1.0.1')
  manifests.set('/download/channel-beta/beta.json', 'v1.1.0-beta.2')
  for (const [args, tag] of [[[], 'v1.0.1'], [['--beta'], 'v1.1.0-beta.2']]) {
    result = await run(args)
    assert.equal(result.code, 0, result.stderr)
    assert.equal((await takeCalls())[1], tag)
  }
  assert.equal(apiCalls, 0)

  // A manifest naming a tag of another channel is ignored, and nothing is installed without a tag.
  manifests.set('/latest/download/stable.json', 'v1.1.0-beta.2')
  result = await run([])
  assert.notEqual(result.code, 0)
  assert.match(result.stderr, /Could not find the stable releases/)
  assert.deepEqual(await takeCalls(), [])
  apiLimited = false
  manifests.clear()

  // An exact version skips the lookup.
  result = await run(['--version', 'v1.0.0'])
  assert.equal(result.code, 0, result.stderr)
  assert.equal((await takeCalls())[1], 'v1.0.0')

  // Tampered archive, wrong signing key and missing archive install nothing.
  for (const [tag, message] of [
    ['v0.9.0', 'do not match the signed checksum'],
    ['v0.8.0', 'signature is not valid'],
    ['v0.7.0', 'has no installer files'],
  ]) {
    result = await run(['--version', tag])
    assert.notEqual(result.code, 0, `${tag} should fail`)
    assert.match(result.stderr, new RegExp(message))
    assert.deepEqual(await takeCalls(), [], `${tag} must not run the installer`)
  }

  // Bad input is refused before anything is downloaded.
  result = await run(['--version', 'v1.0.0;rm'])
  assert.notEqual(result.code, 0)
  result = await run(['--channel', 'experimental'])
  assert.notEqual(result.code, 0)
  assert.deepEqual(await takeCalls(), [])

  // Plain HTTP is refused outside tests.
  const insecure = spawnSync('sh', [installerPath.replace(/\\/g, '/'), '--version', 'v1.0.0'], {
    env: { ...process.env, TEGRA_AGENT_DOWNLOAD_BASE_URL: `${base}/download` },
    encoding: 'utf8',
  })
  assert.notEqual(insecure.status, 0)
  assert.match(insecure.stderr, /must use HTTPS/)

  console.log('agent installer: ok')
} finally {
  server.close()
  await rm(testRoot, { recursive: true, force: true })
}
