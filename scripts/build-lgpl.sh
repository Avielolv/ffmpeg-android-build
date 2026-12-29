#!/usr/bin/env bash
set -euo pipefail

# Entrada de la variante LGPL distribuible que llama el workflow
# "Build FFmpeg LGPL for Android": build-lgpl.sh <arch> [ffmpeg_version]
# Delega en build.sh con VARIANT=lgpl; la variante full no se toca.
ARCH="${1:?Usage: build-lgpl.sh <arm64-v8a|armeabi-v7a|x86_64> [ffmpeg_version]}"
export VARIANT=lgpl
export FFMPEG_VERSION="${2:-${FFMPEG_VERSION:-n9.1}}"
export API="${API:-${ANDROID_API:-29}}"

# El workflow LGPL instala menos herramientas que el full; build.sh usa
# autoreconf/wget/git. En CI, instala solo lo que falte.
if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
  missing=()
  for tool in git wget autoreconf automake libtoolize python3; do
    command -v "$tool" >/dev/null 2>&1 || missing+=("$tool")
  done
  if [ "${#missing[@]}" -gt 0 ]; then
    echo "=== Installing missing build tools: ${missing[*]} ==="
    sudo apt-get update
    sudo apt-get install -y autoconf automake libtool git wget python3 texinfo zlib1g-dev
  fi
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec bash "$SCRIPT_DIR/build.sh" "$ARCH"
