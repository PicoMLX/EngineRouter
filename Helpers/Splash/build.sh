#!/bin/bash
set -euo pipefail
exec bash "$(dirname "$0")/../NativeWorker/build.sh" splash "$@"
