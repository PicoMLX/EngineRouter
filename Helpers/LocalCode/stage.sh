#!/bin/bash
# Prepare a trusted native build for the optional EngineRouter companion.
set -euo pipefail
if [[ $# != 2 || ! -f "$1" || -e "$2" ]]; then
    echo "Usage: $0 /path/to/PicoLocalCodeNative.dylib <new staging directory>" >&2
    exit 2
fi
# Read the library's own provenance. The fork may have advanced since the build.
revision=$(/usr/bin/python3 - "$1" <<'PY'
import ctypes
import json
from pathlib import Path
import re
import sys

lib = ctypes.CDLL(str(Path(sys.argv[1]).resolve()))
for name in ("open_v2", "open_v3", "close_v2", "resident_bytes_v2", "tokenize_v3",
             "detokenize_v2", "generate_tokens_v3", "chat_v1", "count_chat_tokens_v1",
             "build_info_v1"):
    if not hasattr(lib, "pico_local_code_" + name):
        sys.exit("Rebuild the Local Code fork with " + name)
lib.pico_local_code_build_info_v1.restype = ctypes.c_char_p
info = json.loads(lib.pico_local_code_build_info_v1() or b"{}")
revision = info.get("revision", "")
if not re.fullmatch("[a-fA-F0-9]{40}", revision) or info.get("dirty") is not False:
    sys.exit("The Local Code build must identify a clean fork revision.")
print(revision)
PY
)
mkdir -p "$2/LocalCode-Licenses"
out=$(cd "$2" && pwd)
gh api "repos/PicoMLX/local-code-community/contents/LICENSE.md?ref=$revision" \
    -H 'Accept: application/vnd.github.raw+json' > "$out/LocalCode-Licenses/LICENSE.md"
test -s "$out/LocalCode-Licenses/LICENSE.md"
printf '%s\n' 'Local Code native library' \
    "https://github.com/PicoMLX/local-code-community/tree/$revision" > "$out/LocalCode-Licenses/SOURCE.txt"
install -m 755 "$1" "$out/PicoLocalCodeNative.dylib"
printf 'LOCAL_CODE_LIBRARY=%s/PicoLocalCodeNative.dylib\n' "$out"
