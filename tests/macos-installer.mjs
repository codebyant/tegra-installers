import assert from 'node:assert/strict'
import { createHash } from 'node:crypto'
import { createServer } from 'node:http'
import { access, chmod, mkdir, mkdtemp, readFile, readdir, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { spawn } from 'node:child_process'

// macOS tools are replaced by small stand-ins, so this runs on Linux too.
// The macOS job in CI runs the installer against the real ones.
const installerPath = resolve('installers/macos/install.sh')
const testRoot = await mkdtemp(join(tmpdir(), 'tegra-macos-test-'))
const fakeBin = join(testRoot, 'bin')
const homeDir = join(testRoot, 'home')
const installDir = join(testRoot, 'Applications')
const tempDir = join(testRoot, 'tmp')
const openCallPath = join(testRoot, 'open-call.txt')
const installedVersionPath = join(installDir, 'Tegra.app', 'Contents', 'version.txt')
for (const dir of [fakeBin, homeDir, installDir, tempDir]) await mkdir(dir, { recursive: true })

async function writeExecutable(name, content) {
  const path = join(fakeBin, name)
  await writeFile(path, `#!/usr/bin/env bash\n${content}\n`, 'utf8')
  await chmod(path, 0o755)
}

await writeExecutable('id', 'printf "%s\\n" "${TEGRA_TEST_UID:-1000}"')
await writeExecutable('uname', 'printf "%s\\n" "${TEGRA_TEST_SYSTEM:-Darwin}"')
await writeExecutable('sysctl', 'printf "%s\\n" "${TEGRA_TEST_ARM64:-1}"')
await writeExecutable('sw_vers', 'printf "%s\\n" "${TEGRA_TEST_MACOS:-15.1}"')
await writeExecutable('pgrep', '[[ "${TEGRA_TEST_RUNNING:-0}" == 1 ]]')
await writeExecutable('codesign', '[[ "${TEGRA_TEST_BAD_SIGNATURE:-0}" != 1 ]]')
await writeExecutable('defaults', 'printf "en_US\\n"')
await writeExecutable('open', 'printf "%s\\n" "$1" > "$TEGRA_TEST_OPEN_CALL_PATH"')
await writeExecutable('ditto', '[[ "${TEGRA_TEST_COPY_FAILS:-0}" != 1 ]] || { mkdir -p "$2"; exit 1; }\ncp -R "$1" "$2"')
await writeExecutable('hdiutil', `[[ "$1" == attach ]] || exit 0
image="$2"
while [[ "$1" != -mountpoint ]]; do shift; done
mkdir -p "$2/Tegra.app/Contents"
cp "$image" "$2/Tegra.app/Contents/version.txt"
printf '{"CFBundleIdentifier":"%s"}' "\${TEGRA_TEST_BUNDLE_ID:-com.seijin.tegramc.app}" > "$2/Tegra.app/Contents/Info.plist"`)
await writeExecutable('plutil', `node -e '
let value = JSON.parse(require("fs").readFileSync(process.argv[2], "utf8"))
for (const key of process.argv[1].split(".")) value = value?.[key]
if (value === undefined) process.exit(1)
console.log(value)' "$2" "\${@: -1}"`)

const bodies = { stable: 'stable build', beta: 'beta build' }
const sha512 = (body) => createHash('sha512').update(body).digest('base64')
let stableChecksum = sha512(bodies.stable)

const server = createServer((request, response) => {
  const origin = `http://127.0.0.1:${server.address().port}`
  if (request.url === '/versions') {
    response.end(JSON.stringify({
      mac_arm64: { version: '1.2.3', url: `${origin}/stable.dmg`, checksum: stableChecksum },
      beta: { mac_arm64: { version: '1.3.0-beta.1', url: `${origin}/beta.dmg`, checksum: sha512(bodies.beta) } },
    }))
    return
  }
  const body = bodies[request.url?.slice(1).replace('.dmg', '')]
  if (body) return void response.end(body)
  response.statusCode = 404
  response.end()
})
await new Promise((done) => server.listen(0, '127.0.0.1', done))
const apiUrl = `http://127.0.0.1:${server.address().port}/versions`

function runInstaller(args = [], extraEnv = {}) {
  return new Promise((done, reject) => {
    const child = spawn('bash', [installerPath, ...args], {
      env: {
        ...process.env,
        HOME: homeDir,
        TMPDIR: tempDir,
        PATH: `${fakeBin}:${process.env.PATH}`,
        LC_ALL: '',
        LANG: 'en_US.UTF-8',
        TEGRA_INSTALL_DIR: installDir,
        TEGRA_ALLOW_INSECURE_TEST_URLS: '1',
        TEGRA_DOWNLOADS_API_URL: apiUrl,
        TEGRA_TEST_OPEN_CALL_PATH: openCallPath,
        ...extraEnv,
      },
      stdio: ['ignore', 'pipe', 'pipe'],
    })
    let output = ''
    child.stdout.on('data', (chunk) => { output += chunk })
    child.stderr.on('data', (chunk) => { output += chunk })
    child.on('error', reject)
    child.on('close', (code) => done({ code, output }))
  })
}

async function assertRefused(expected, args, env, code = 1) {
  const before = await readFile(installedVersionPath, 'utf8').catch(() => null)
  const result = await runInstaller(args, env)
  assert.equal(result.code, code, result.output)
  assert.match(result.output, expected)
  assert.equal(await readFile(installedVersionPath, 'utf8').catch(() => null), before)
  await assertNoLeftovers()
}

async function assertNoLeftovers() {
  assert.deepEqual((await readdir(installDir)).filter((name) => name !== 'Tegra.app'), [])
  assert.deepEqual(await readdir(tempDir), [])
}

try {
  await assertRefused(/macOS only/, [], { TEGRA_TEST_SYSTEM: 'Linux' })
  await assertRefused(/without sudo/, [], { TEGRA_TEST_UID: '0' })
  await assertRefused(/Apple Silicon/, [], { TEGRA_TEST_ARM64: '0' })
  await assertRefused(/macOS 12/, [], { TEGRA_TEST_MACOS: '11.7' })
  await assertRefused(/Unknown option/, ['--nope'], {}, 2)
  await assertRefused(/Invalid channel/, ['--channel', 'nope'], {}, 2)
  await assertRefused(/official Tegra CDN/, [], { TEGRA_ALLOW_INSECURE_TEST_URLS: '0' })

  let result = await runInstaller()
  assert.equal(result.code, 0, result.output)
  assert.equal(await readFile(installedVersionPath, 'utf8'), bodies.stable)
  assert.equal((await readFile(openCallPath, 'utf8')).trim(), join(installDir, 'Tegra.app'))
  await assertNoLeftovers()

  // An update replaces the installed app and --no-open keeps it closed.
  await rm(openCallPath)
  result = await runInstaller(['--beta', '--no-open'])
  assert.equal(result.code, 0, result.output)
  assert.equal(await readFile(installedVersionPath, 'utf8'), bodies.beta)
  await assert.rejects(access(openCallPath))
  await assertNoLeftovers()

  // Every failure from here keeps the installed beta in place.
  await assertRefused(/Tegra is open/, [], { TEGRA_TEST_RUNNING: '1' })
  await assertRefused(/valid macOS release/, ['--nightly'])
  await assertRefused(/valid Tegra app/, [], { TEGRA_TEST_BUNDLE_ID: 'com.example.other' })
  await assertRefused(/valid Tegra app/, [], { TEGRA_TEST_BAD_SIGNATURE: '1' })
  await assertRefused(/Installing to/, [], { TEGRA_TEST_COPY_FAILS: '1' })
  stableChecksum = sha512('something else')
  await assertRefused(/checksum does not match/)

  result = await runInstaller(['--beta', '--no-open'], { LANG: 'pt_BR.UTF-8' })
  assert.match(result.output, /Instalação concluída/)
  console.log('macOS installer tests passed.')
} finally {
  server.close()
  await rm(testRoot, { recursive: true, force: true })
}
