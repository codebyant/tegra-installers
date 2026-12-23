#!/bin/sh
# Tegra Agent (tegrad) installer.
# Public source: https://github.com/codebyant/tegra-installers
#
# Finds the requested tegrad release on GitHub, checks the Ed25519 signature of its
# SHA256SUMS against the key embedded below, checks the installer archive against it,
# and runs that release's own install.sh (which verifies the binary the same way).
# Every option this script does not know is passed on to install.sh,
# for example --allow-lan 192.168.1.0/24 or --uninstall.

set -eu

agent_repo_api="${TEGRA_AGENT_RELEASES_API_URL:-https://api.github.com/repos/codebyant/tegrad}"
agent_download_base="${TEGRA_AGENT_DOWNLOAD_BASE_URL:-https://github.com/codebyant/tegrad/releases/download}"
agent_allow_insecure_test_urls="${TEGRA_ALLOW_INSECURE_TEST_URLS:-0}"
agent_archive='tegrad-install.tar.gz'

# Production release signing key of tegrad (same key as install/install.sh and src/update/release-key.ts).
agent_public_key_pem='-----BEGIN PUBLIC KEY-----
MCowBQYDK2VwAyEAfBWbUN+DBI64nMpknJTyQy5dm9kNxqmuHnTCMZm/M9Q=
-----END PUBLIC KEY-----'

agent_channel='stable'
agent_version=''
agent_forward=''

agent_log() {
  printf '[Tegra Agent] %s\n' "$1"
}

agent_die() {
  printf '[Tegra Agent] %s\n' "$1" >&2
  exit 1
}

agent_usage() {
  cat <<'USAGE'
Usage: install-agent.sh [--stable|--beta|--nightly | --channel <name>] [--version vX.Y.Z] [install.sh options]

Installs or updates the Tegra Agent (tegrad) on this Linux machine.

  --stable, --beta, --nightly   Release channel to install from (default: stable)
  --channel <name>              Same as above
  --version <tag>               Install this exact release tag instead of the newest one
  -h, --help                    Show this help

Other options go to the release's install.sh, for example:
  --allow-lan <cidr>            Let players on this local network reach the servers directly
  --uninstall                   Remove the agent and keep its data
USAGE
}

# Quotes one argument so it survives the eval below unchanged.
agent_quote() {
  printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --stable|--beta|--nightly)
      agent_channel="${1#--}"
      ;;
    --channel)
      [ "$#" -ge 2 ] || agent_die 'Option --channel requires a value: stable, beta or nightly.'
      shift
      agent_channel="$1"
      ;;
    --channel=*)
      agent_channel="${1#--channel=}"
      ;;
    --version)
      [ "$#" -ge 2 ] || agent_die 'Option --version requires a release tag, for example v1.0.1.'
      shift
      agent_version="$1"
      ;;
    --version=*)
      agent_version="${1#--version=}"
      ;;
    -h|--help)
      agent_usage
      exit 0
      ;;
    *)
      agent_forward="${agent_forward} $(agent_quote "$1")"
      ;;
  esac
  shift
done

case "$agent_channel" in
  stable|beta|nightly) ;;
  *) agent_die "Invalid channel: ${agent_channel}. Expected stable, beta or nightly." ;;
esac

if [ -n "$agent_version" ]; then
  case "$agent_version" in
    v[0-9]*) ;;
    *) agent_die "Invalid release tag: ${agent_version}. Expected something like v1.0.1." ;;
  esac
  case "$agent_version" in
    *[!A-Za-z0-9.+-]*) agent_die "Invalid release tag: ${agent_version}." ;;
  esac
fi

if [ "$agent_allow_insecure_test_urls" != '1' ]; then
  case "$agent_repo_api" in https://*) ;; *) agent_die 'Release API must use HTTPS.' ;; esac
  case "$agent_download_base" in https://*) ;; *) agent_die 'Download URL must use HTTPS.' ;; esac
elif [ -n "${TEGRA_AGENT_TEST_PUBLIC_KEY_PEM:-}" ]; then
  agent_public_key_pem="$TEGRA_AGENT_TEST_PUBLIC_KEY_PEM"
fi

[ "$(uname -s)" = 'Linux' ] || agent_die 'The Tegra Agent runs on Linux only.'
case "$(uname -m)" in
  x86_64|amd64|aarch64|arm64) ;;
  *) agent_die "Unsupported CPU architecture: $(uname -m). Supported: x86_64 and aarch64." ;;
esac

for agent_tool in openssl sha256sum tar; do
  command -v "$agent_tool" >/dev/null 2>&1 || agent_die "'${agent_tool}' is required. Install it and run this again."
done

if command -v curl >/dev/null 2>&1; then
  agent_fetcher='curl'
elif command -v wget >/dev/null 2>&1; then
  agent_fetcher='wget'
else
  agent_die "Either 'curl' or 'wget' is required."
fi

agent_fetch() {
  if [ "$agent_fetcher" = 'curl' ]; then
    if [ "$agent_allow_insecure_test_urls" = '1' ]; then
      curl -fsSL -o "$2" "$1"
    else
      curl -fsSL --proto '=https' --tlsv1.2 -o "$2" "$1"
    fi
  elif [ "$agent_allow_insecure_test_urls" = '1' ]; then
    wget -q -O "$2" "$1"
  else
    wget -q --https-only -O "$2" "$1"
  fi
}

if [ "$(id -u)" -eq 0 ]; then
  agent_sudo=''
elif command -v sudo >/dev/null 2>&1; then
  agent_sudo='sudo'
else
  agent_die 'Run this as root or install sudo.'
fi

agent_tmp=$(mktemp -d)
trap 'rm -rf -- "$agent_tmp"' EXIT INT TERM

# Keeps the first tag of the channel among the ones read from stdin.
agent_pick_tag() {
  while IFS= read -r agent_tag; do
    case "${agent_channel}:${agent_tag}" in
      stable:v*-*) ;;
      stable:v*) printf '%s\n' "$agent_tag"; break ;;
      beta:v*-beta.*) printf '%s\n' "$agent_tag"; break ;;
      nightly:v*-nightly.*) printf '%s\n' "$agent_tag"; break ;;
    esac
  done
}

# Reads the newest tag from the channel manifest published with the releases. It is a plain
# download: GitHub's API allows only 60 anonymous requests per hour for a whole IP address.
# The tag is only a pointer here; what gets installed is still checked against the signature.
agent_manifest_tag() {
  if [ "$agent_channel" = 'stable' ]; then
    agent_manifest_url="${agent_download_base%/download}/latest/download/stable.json"
  else
    agent_manifest_url="${agent_download_base}/channel-${agent_channel}/${agent_channel}.json"
  fi
  agent_fetch "$agent_manifest_url" "${agent_tmp}/channel.json" 2>/dev/null || return 0
  sed -n 's/.*"tag"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "${agent_tmp}/channel.json" | agent_pick_tag
}

# Falls back to GitHub's release list (newest first) when there is no manifest to read.
agent_resolve_tag() {
  agent_found=$(agent_manifest_tag)
  if [ -n "$agent_found" ]; then
    printf '%s\n' "$agent_found"
    return 0
  fi
  if [ "$agent_channel" = 'stable' ]; then
    agent_fetch "${agent_repo_api}/releases/latest" "${agent_tmp}/releases.json" || return 1
  else
    agent_fetch "${agent_repo_api}/releases?per_page=50" "${agent_tmp}/releases.json" || return 1
  fi
  sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "${agent_tmp}/releases.json" | agent_pick_tag
}

if [ -z "$agent_version" ]; then
  agent_version=$(agent_resolve_tag) \
    || agent_die "Could not find the ${agent_channel} releases. Try again later or pass --version."
  [ -n "$agent_version" ] || agent_die "No ${agent_channel} release of the Tegra Agent is available yet."
fi

agent_log "Installing Tegra Agent ${agent_version}..."
agent_base="${agent_download_base}/${agent_version}"
agent_fetch "${agent_base}/SHA256SUMS" "${agent_tmp}/SHA256SUMS" \
  || agent_die "Could not download SHA256SUMS of ${agent_version}."
agent_fetch "${agent_base}/SHA256SUMS.sig" "${agent_tmp}/SHA256SUMS.sig" \
  || agent_die "Could not download SHA256SUMS.sig of ${agent_version}."
agent_fetch "${agent_base}/${agent_archive}" "${agent_tmp}/${agent_archive}" \
  || agent_die "Release ${agent_version} has no installer files (${agent_archive})."

# Ed25519 signature over "TEGRA_SHA256SUMS_V1\0" + SHA256SUMS, as signed by tegrad's release workflow.
agent_sig=$(tr -d '\r\n\t ' < "${agent_tmp}/SHA256SUMS.sig")
case "$agent_sig" in
  ''|*[!A-Za-z0-9_-]*) agent_die 'SHA256SUMS.sig is not a valid signature.' ;;
esac
[ "${#agent_sig}" -eq 86 ] || agent_die 'SHA256SUMS.sig has the wrong length.'
printf '%s==' "$agent_sig" | tr '_-' '/+' | openssl base64 -d -A > "${agent_tmp}/sig.bin" \
  || agent_die 'Could not decode SHA256SUMS.sig.'
printf '%s\n' "$agent_public_key_pem" > "${agent_tmp}/release-key.pem"
{ printf 'TEGRA_SHA256SUMS_V1\000'; cat "${agent_tmp}/SHA256SUMS"; } > "${agent_tmp}/signed-input"
openssl pkeyutl -verify -pubin -inkey "${agent_tmp}/release-key.pem" -rawin \
  -in "${agent_tmp}/signed-input" -sigfile "${agent_tmp}/sig.bin" >/dev/null 2>&1 \
  || agent_die 'The release signature is not valid. Nothing was installed.'

agent_expected=$(awk -v name="$agent_archive" '{ file = $2; sub(/^\*/, "", file); if (file == name) { print $1; exit } }' "${agent_tmp}/SHA256SUMS")
[ -n "$agent_expected" ] || agent_die "SHA256SUMS of ${agent_version} does not list ${agent_archive}."
agent_actual=$(sha256sum "${agent_tmp}/${agent_archive}" | awk '{ print $1 }')
[ "$agent_actual" = "$agent_expected" ] || agent_die 'The installer files do not match the signed checksum. Nothing was installed.'

mkdir "${agent_tmp}/install"
tar -xzf "${agent_tmp}/${agent_archive}" -C "${agent_tmp}/install" --no-same-owner \
  || agent_die 'Could not unpack the installer files.'
[ -f "${agent_tmp}/install/install.sh" ] || agent_die 'The installer files have no install.sh.'

agent_log 'Signature checked. Running the release installer (it needs root).'
eval "${agent_sudo} sh \"\${agent_tmp}/install/install.sh\" --version \"\${agent_version}\"${agent_forward}"
