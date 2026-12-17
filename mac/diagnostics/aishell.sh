#!/bin/bash
# Fetch only the pinned AISHELL-3 test utterances and their labels when explicitly run.
# Optional argument: a directory with the same files for offline validation.
set -euo pipefail
cd "$(dirname "$0")"
case "${AISHELL_SPLIT:-development}" in
  development) checksums="$PWD/aishell.sha256" ;;
  validation) checksums="$PWD/aishell-validation.sha256" ;;
  *) echo "AISHELL_SPLIT must be development or validation" >&2; exit 2 ;;
esac
base="https://huggingface.co/datasets/AISHELL/AISHELL-3/resolve/f20d5db4a31fe779ef07bb1af4ea92da5c786622/test"
if [[ $# -eq 0 ]]; then
  folder="$(mktemp -d)"
  trap 'rm -rf "$folder"' EXIT
  while read -r digest name; do
    case "$name" in
      content.txt) url="$base/$name" ;;
      spk-info.txt) url="${base%/test}/$name" ;;
      SSB????????.wav) url="$base/wav/${name:0:7}/$name" ;;
      *) exit 2 ;;
    esac
    curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
      --retry 2 --max-time 90 --max-filesize 5000000 "$url" -o "$folder/$name"
  done < "$checksums"
elif [[ $# -eq 1 && "$1" == /* && -d "$1" ]]; then
  folder="$1"
else
  echo "Usage: aishell.sh [absolute-path-to-existing-test-files]" >&2
  exit 2
fi
(cd "$folder" && shasum -a 256 -c "$checksums")
export VOXLOCK="${VOXLOCK:-$PWD/../../models/VoxLock}"
AISHELL_INPUT="$folder" CORPUS=aishell ./mandarin.sh
