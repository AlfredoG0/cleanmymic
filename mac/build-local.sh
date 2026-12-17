#!/bin/sh
# Build only. Never install, launch, alter the original app, or use a signing identity.
# The matching release's Recovery archive supplies the C header and unsigned libraries.
set -eu
here=$(CDPATH= cd -P "$(dirname "$0")" && pwd)
source_app=/Applications/CleanMyMic.app
recovery="$here/../models/Recovery"
mode=full
voxlock=''

usage() {
  echo "Usage: $0 [--source-app PATH] [[--recovery PATH] [--voxlock PATH] | --base-only]" >&2
  exit 2
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --source-app)
      [ "$#" -ge 2 ] && [ -n "$2" ] || usage
      source_app=$2
      shift 2 ;;
    --recovery)
      [ "$#" -ge 2 ] && [ -n "$2" ] && [ "$mode" = full ] || usage
      recovery=$2
      mode=explicit
      shift 2 ;;
    --voxlock)
      [ "$#" -ge 2 ] && [ -n "$2" ] && [ -z "$voxlock" ] && [ "$mode" != base ] || usage
      voxlock=$2
      shift 2 ;;
    --base-only)
      [ "$mode" = full ] && [ -z "$voxlock" ] || usage
      mode=base
      shift ;;
    *) usage ;;
  esac
done

source_app=$(CDPATH= cd -P "$source_app" && pwd)
if [ "$mode" = base ]; then
  recovery=''
else
  test -d "$recovery" || {
    echo "Missing Recovery archive at $recovery. Unpack v0.3.0 or explicitly use --base-only." >&2
    exit 1
  }
  recovery=$(CDPATH= cd -P "$recovery" && pwd)
fi
if [ -n "$voxlock" ]; then
  test -d "$voxlock" && test ! -L "$voxlock" || {
    echo "Expected a VoxLock model directory: $voxlock" >&2
    exit 1
  }
  voxlock=$(CDPATH= cd -P "$voxlock" && pwd)
fi
exec "$here/bundle.sh" --local "$source_app" "$recovery" "$voxlock"
