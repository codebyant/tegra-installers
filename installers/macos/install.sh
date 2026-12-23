#!/usr/bin/env bash

set -Eeuo pipefail

# Public source: https://github.com/codebyant/tegra-installers
# This installer does not require sudo. It has to run on the bash 3.2 that ships with macOS.

tegra_api_url="${TEGRA_DOWNLOADS_API_URL:-https://api.tegramc.com/downloads/versions}"
tegra_allow_insecure_test_urls="${TEGRA_ALLOW_INSECURE_TEST_URLS:-0}"
tegra_bundle_id='com.seijin.tegramc.app'
tegra_channel='stable'
tegra_open_after=1
tegra_temp_dir=''
tegra_mount_dir=''
tegra_staged_app=''
tegra_previous_app=''
tegra_app_path=''

tegra_log() {
  printf '[Tegra] %s\n' "$1"
}

tegra_fail() {
  printf '[Tegra] %s\n' "$1" >&2
  exit 1
}

tegra_cleanup() {
  if [[ -n "$tegra_mount_dir" ]]; then
    hdiutil detach "$tegra_mount_dir" -force -quiet >/dev/null 2>&1 || true
  fi
  # An interrupted swap puts the previous version back.
  if [[ -n "$tegra_previous_app" && -d "$tegra_previous_app" && ! -d "$tegra_app_path" ]]; then
    mv "$tegra_previous_app" "$tegra_app_path" || true
  fi
  if [[ -n "$tegra_staged_app" ]]; then
    rm -rf -- "$tegra_staged_app"
  fi
  if [[ -n "$tegra_temp_dir" ]]; then
    rm -rf -- "$tegra_temp_dir"
  fi
}

tegra_set_messages() {
  local tegra_language="${LC_ALL:-${LANG:-}}"
  # A Mac terminal may not export LANG in the system language.
  if [[ -z "$tegra_language" || "$tegra_language" == C* ]]; then
    tegra_language="$(defaults read -g AppleLocale 2>/dev/null || true)"
  fi

  if [[ "$tegra_language" == pt* ]]; then
    tegra_msg_start='Preparando a instalação do Tegra para o macOS.'
    tegra_msg_root='Execute este instalador sem sudo.'
    tegra_msg_system='Este instalador é só para macOS.'
    tegra_msg_version='O Tegra requer o macOS 12 ou mais recente.'
    tegra_msg_arch='O Tegra para macOS requer um Mac com Apple Silicon (M1 ou mais recente).'
    tegra_msg_missing='Comando necessário não encontrado:'
    tegra_msg_running='O Tegra está aberto. Feche o launcher e execute este comando novamente.'
    tegra_msg_metadata="Consultando a versão mais recente do canal $tegra_channel."
    tegra_msg_bad_metadata='A API não retornou dados válidos para o macOS.'
    tegra_msg_untrusted_url='O endereço de download recebido não pertence ao CDN oficial do Tegra.'
    tegra_msg_downloading='Baixando o Tegra'
    tegra_msg_checksum='Verificando a integridade do download.'
    tegra_msg_checksum_failed='O checksum do arquivo não corresponde ao valor publicado. Nada foi instalado.'
    tegra_msg_bad_app='O arquivo baixado não contém um aplicativo válido do Tegra. Nada foi instalado.'
    tegra_msg_installing='Instalando em'
    tegra_msg_done='Instalação concluída. O Tegra está em'
    tegra_msg_update='Para atualizar, execute este mesmo comando novamente.'
  else
    tegra_msg_start='Preparing Tegra installation for macOS.'
    tegra_msg_root='Run this installer without sudo.'
    tegra_msg_system='This installer is for macOS only.'
    tegra_msg_version='Tegra requires macOS 12 or later.'
    tegra_msg_arch='Tegra for macOS requires a Mac with Apple Silicon (M1 or newer).'
    tegra_msg_missing='Required command not found:'
    tegra_msg_running='Tegra is open. Quit the launcher and run this command again.'
    tegra_msg_metadata="Checking the latest $tegra_channel release."
    tegra_msg_bad_metadata='The API did not return valid macOS release data.'
    tegra_msg_untrusted_url='The received download address does not belong to the official Tegra CDN.'
    tegra_msg_downloading='Downloading Tegra'
    tegra_msg_checksum='Verifying download integrity.'
    tegra_msg_checksum_failed='The file checksum does not match the published value. Nothing was installed.'
    tegra_msg_bad_app='The downloaded file does not contain a valid Tegra app. Nothing was installed.'
    tegra_msg_installing='Installing to'
    tegra_msg_done='Installation complete. Tegra is in'
    tegra_msg_update='To update, run this same command again.'
  fi
}

tegra_parse_arguments() {
  while [[ "$#" -gt 0 ]]; do
    case "$1" in
      --no-open)
        tegra_open_after=0
        ;;
      --stable|--beta|--nightly|--experimental)
        tegra_channel="${1#--}"
        ;;
      --channel)
        if [[ "$#" -lt 2 ]]; then
          printf '%s\n' 'Option --channel requires a value: stable, beta, nightly or experimental.' >&2
          exit 2
        fi
        shift
        tegra_channel="$1"
        ;;
      --channel=*)
        tegra_channel="${1#--channel=}"
        ;;
      --help|-h)
        printf '%s\n' 'Usage: install-mac.sh [--stable|--beta|--nightly|--experimental | --channel stable|beta|nightly|experimental] [--no-open]'
        exit 0
        ;;
      *)
        printf 'Unknown option: %s\n' "$1" >&2
        exit 2
        ;;
    esac
    shift
  done

  case "$tegra_channel" in
    stable|beta|nightly|experimental)
      ;;
    *)
      printf 'Invalid channel: %s. Expected stable, beta, nightly or experimental.\n' "$tegra_channel" >&2
      exit 2
      ;;
  esac
}

tegra_check_system() {
  local tegra_command tegra_macos_version

  [[ "$(uname -s)" == 'Darwin' ]] || tegra_fail "$tegra_msg_system"
  [[ "$(id -u)" -ne 0 ]] || tegra_fail "$tegra_msg_root"

  for tegra_command in curl plutil openssl hdiutil ditto codesign mktemp; do
    command -v "$tegra_command" >/dev/null 2>&1 || tegra_fail "$tegra_msg_missing $tegra_command"
  done

  # uname reports x86_64 in a terminal running under Rosetta, so ask the hardware.
  [[ "$(sysctl -n hw.optional.arm64 2>/dev/null || true)" == '1' ]] || tegra_fail "$tegra_msg_arch"

  tegra_macos_version="$(sw_vers -productVersion)"
  [[ "${tegra_macos_version%%.*}" -ge 12 ]] || tegra_fail "$tegra_msg_version"
}

tegra_is_running() {
  pgrep -x Tegra >/dev/null 2>&1
}

tegra_release_field() {
  local tegra_key="mac_arm64.$1"
  [[ "$tegra_channel" == 'stable' ]] || tegra_key="$tegra_channel.$tegra_key"
  plutil -extract "$tegra_key" raw -o - "$tegra_temp_dir/versions.json" 2>/dev/null
}

tegra_main() {
  local tegra_version tegra_download_url tegra_expected_checksum tegra_actual_checksum
  local tegra_install_dir tegra_dmg_path tegra_source_app tegra_source_id

  tegra_parse_arguments "$@"
  tegra_set_messages
  tegra_log "$tegra_msg_start"
  tegra_check_system
  if tegra_is_running; then
    tegra_fail "$tegra_msg_running"
  fi

  local -a tegra_curl_args
  tegra_curl_args=(
    --fail
    --show-error
    --location
    --retry 3
    --connect-timeout 20
    --user-agent 'Tegra-macOS-Installer/1'
  )
  if [[ "$tegra_allow_insecure_test_urls" != '1' ]]; then
    case "$tegra_api_url" in
      https://api.tegramc.com/*) ;;
      *) tegra_fail "$tegra_msg_untrusted_url" ;;
    esac
    tegra_curl_args+=(--proto '=https' --tlsv1.2)
  fi

  trap tegra_cleanup EXIT
  tegra_temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/tegra-macos.XXXXXX")"

  tegra_log "$tegra_msg_metadata"
  curl "${tegra_curl_args[@]}" --silent --output "$tegra_temp_dir/versions.json" "$tegra_api_url"
  tegra_version="$(tegra_release_field version)" || tegra_fail "$tegra_msg_bad_metadata"
  tegra_download_url="$(tegra_release_field url)" || tegra_fail "$tegra_msg_bad_metadata"
  tegra_expected_checksum="$(tegra_release_field checksum)" || tegra_fail "$tegra_msg_bad_metadata"
  if [[ -z "$tegra_version" || -z "$tegra_download_url" || -z "$tegra_expected_checksum" ]]; then
    tegra_fail "$tegra_msg_bad_metadata"
  fi

  if [[ "$tegra_allow_insecure_test_urls" != '1' ]]; then
    case "$tegra_download_url" in
      https://updates.tegramc.com/*) ;;
      *) tegra_fail "$tegra_msg_untrusted_url" ;;
    esac
  fi

  tegra_dmg_path="$tegra_temp_dir/Tegra.dmg"
  tegra_log "$tegra_msg_downloading $tegra_version."
  curl "${tegra_curl_args[@]}" --progress-bar --output "$tegra_dmg_path" "$tegra_download_url"

  tegra_log "$tegra_msg_checksum"
  tegra_actual_checksum="$(openssl dgst -sha512 -binary "$tegra_dmg_path" | openssl base64 -A)"
  [[ "$tegra_actual_checksum" == "$tegra_expected_checksum" ]] || tegra_fail "$tegra_msg_checksum_failed"

  mkdir "$tegra_temp_dir/volume"
  tegra_mount_dir="$tegra_temp_dir/volume"
  hdiutil attach "$tegra_dmg_path" -nobrowse -readonly -noautoopen -quiet -mountpoint "$tegra_mount_dir" </dev/null

  tegra_source_app="$tegra_mount_dir/Tegra.app"
  tegra_source_id="$(plutil -extract CFBundleIdentifier raw -o - "$tegra_source_app/Contents/Info.plist" 2>/dev/null || true)"
  [[ "$tegra_source_id" == "$tegra_bundle_id" ]] || tegra_fail "$tegra_msg_bad_app"
  codesign --verify --deep "$tegra_source_app" >/dev/null 2>&1 || tegra_fail "$tegra_msg_bad_app"

  # Standard accounts can't write to /Applications; their own folder works without sudo.
  tegra_install_dir="${TEGRA_INSTALL_DIR:-/Applications}"
  if [[ -z "${TEGRA_INSTALL_DIR:-}" && ! -w "$tegra_install_dir" ]]; then
    tegra_install_dir="$HOME/Applications"
  fi
  mkdir -p "$tegra_install_dir"
  tegra_app_path="$tegra_install_dir/Tegra.app"
  tegra_log "$tegra_msg_installing $tegra_install_dir."

  # Copied next to the destination first, so the installed version is only
  # replaced once the new one is complete.
  tegra_staged_app="$tegra_install_dir/.Tegra.app.new.$$"
  ditto "$tegra_source_app" "$tegra_staged_app"

  # The download takes a while; the launcher may have been opened meanwhile.
  if tegra_is_running; then
    tegra_fail "$tegra_msg_running"
  fi
  if [[ -d "$tegra_app_path" ]]; then
    tegra_previous_app="$tegra_install_dir/.Tegra.app.old.$$"
    mv "$tegra_app_path" "$tegra_previous_app"
  fi
  mv "$tegra_staged_app" "$tegra_app_path"
  if [[ -n "$tegra_previous_app" ]]; then
    rm -rf -- "$tegra_previous_app"
  fi

  tegra_log "$tegra_msg_done $tegra_app_path."
  tegra_log "$tegra_msg_update"
  if [[ "$tegra_open_after" -eq 1 ]]; then
    open "$tegra_app_path" || true
  fi
}

# Everything runs from here, so a download of this script cut in half does nothing.
tegra_main "$@"
