# Tegra installers

Official, auditable installation scripts for [Tegra](https://tegramc.com).

The launcher itself lives in a separate repository. This repository contains only the small scripts used to install Tegra on supported operating systems.

## Available installers

| Platform | Status | Source |
| --- | --- | --- |
| SteamOS, Steam Deck and Steam Machine | Available | [`installers/steamos/install.sh`](installers/steamos/install.sh) |
| macOS (Apple Silicon) | Available | [`installers/macos/install.sh`](installers/macos/install.sh) |
| Tegra Agent (Linux servers) | Available | [`installers/agent/install.sh`](installers/agent/install.sh) |
| Generic Linux | Planned | Not available yet |
| Windows | Planned | Not available yet |

## SteamOS

Quick installation:

```bash
curl -fsSL https://get.tegramc.com/install-steamos.sh | bash
```

Install the latest beta instead:

```bash
curl -fsSL https://get.tegramc.com/install-steamos.sh | bash -s -- --beta
```

`--beta`, `--nightly`, and `--experimental` are shorthand for their corresponding
`--channel` values. The default channel is `stable`; pass `--channel stable` to
select it explicitly.

Review before running:

```bash
curl -fsSLo install-tegra.sh https://get.tegramc.com/install-steamos.sh
less install-tegra.sh
bash install-tegra.sh
```

The SteamOS installer:

- does not require `sudo`;
- installs the Tegra AppImage inside the current user's data directory;
- verifies the AppImage SHA-512 checksum before installing it;
- accepts downloads only from Tegra's official CDN;
- creates the desktop entry and registers the `tegra:` protocol;
- adds Tegra to the Steam library using SteamOS's own helper;
- installs Tegra's portrait cover, horizontal cover, hero, logo, and icon files
  for every local Steam account containing the shortcut;
- reads the AppID assigned by Steam without modifying `shortcuts.vdf`;
- does not collect or send installation telemetry.

Steam may refresh custom library artwork only after returning to Gaming Mode or
restarting the client. If Steam has not saved the shortcut yet, artwork setup is
reported as a warning instead of failing the Tegra installation; running the same
installer again safely retries it without requesting a duplicate shortcut.

## macOS

```bash
curl -fsSL https://get.tegramc.com/install-mac.sh | bash
```

Install the latest beta instead:

```bash
curl -fsSL https://get.tegramc.com/install-mac.sh | bash -s -- --beta
```

The channel options are the same as in the SteamOS installer. Pass `--no-open` to
leave Tegra closed after installing. Run the command again to update.

Tegra is not notarized by Apple, so macOS asks for a manual approval when the
`.dmg` is downloaded with a browser. Files downloaded by `curl` are not marked for
that check. In exchange, trust rests on this script and on Tegra's servers: read
the script first if you prefer.

The macOS installer:

- requires a Mac with Apple Silicon and macOS 12 or later;
- does not require `sudo`, and does not change any macOS security setting;
- accepts downloads only from Tegra's official CDN;
- verifies the SHA-512 checksum, the app identifier and the integrity of its
  signature before installing;
- installs to `/Applications`, or to `~/Applications` when the account can't write there;
- keeps the installed version if anything fails;
- does not collect or send installation telemetry.

## Tegra Agent

The Tegra Agent (`tegrad`) runs Minecraft servers on a Linux machine you own and
lets you manage them from the Tegra launcher. Its source lives in
[codebyant/tegrad](https://github.com/codebyant/tegrad).

Quick installation (asks for `sudo`):

```bash
curl -fsSL https://get.tegramc.com/install-agent.sh | sh
```

Then link the machine to your Tegra account:

```bash
tegrad link
```

Install the latest beta or nightly instead with `--beta` or `--nightly`, or an
exact release with `--version v1.0.1`. Every other option goes to the release's
own installer, for example `--allow-lan 192.168.1.0/24` to let players on your
local network reach the servers directly.

The agent installer:

- runs on Linux with systemd (`x86_64` or `aarch64`);
- downloads only from the tegrad GitHub releases;
- checks the Ed25519 signature of the release's `SHA256SUMS` with the key embedded
  in the script, then the checksum of the installer files, before running anything;
- then runs the release's own `install.sh`, which verifies the agent binary the
  same way and sets it up as an unprivileged systemd service;
- does not collect or send installation telemetry.

## Repository structure

```text
installers/
  steamos/       Current SteamOS installer
  agent/         Tegra Agent (tegrad) installer for Linux servers
  linux/         Future generic Linux installers
  macos/         macOS installer
  windows/       Future Windows installers
tests/           Installer integration tests
public/          Static landing page
  steam-library/ Steam library artwork bundled with the installer
```

Each future installer should have its own directory, documentation and tests. Platform-specific scripts must not contain credentials, private endpoints or launcher source code.

## Distribution

The repository is deployed as a static Railway service. `get.tegramc.com` points to that service, and Railway's CDN can cache the public files at the edge.

Railway deploys directly from the default branch. Pull requests run the tests before changes are merged. The official domain remains the canonical installation address; GitHub is the public source and review interface.

### Railway service settings

Railway automatically detects the repository's root `Dockerfile`. Configure the remaining service settings in the Railway dashboard:

- healthcheck path: `/health`;
- restart policy: `On Failure`, with up to 3 retries;
- Serverless: disabled;
- CDN: enabled;
- custom domain: `get.tegramc.com`.

This repository intentionally does not include the deprecated `railway.toml` Config as Code file. Railway's replacement Infrastructure as Code format manages an entire Railway project through explicit CLI `plan` and `apply` operations, so it should only be introduced if the whole project is intentionally moved under IaC management.

## Development

Requirements:

- Node.js 22 or newer
- Bash
- Docker, for validating the production image

Run the integration tests:

```bash
node tests/steamos-installer.mjs
node tests/macos-installer.mjs
```

Build the production container:

```bash
docker build -t tegra-installers .
```

## Security

Please read [SECURITY.md](SECURITY.md) before reporting a vulnerability. Never run a Tegra installer from a domain you do not recognize.

## License

The installation scripts and supporting files in this repository are licensed under the [MIT License](LICENSE).
