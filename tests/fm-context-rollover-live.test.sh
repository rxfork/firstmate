#!/usr/bin/env bash
# Installed Pi RPC lifecycle test, using a synthetic provider without credentials.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_live_gate default-on FM_CONTEXT_ROLLOVER_LIVE pi node
if [ "$(uname -s)" != Linux ]; then
  printf 'skip: main context rollover supports Linux only\n'
  exit 0
fi
PI_VERSION=$(pi --version)
if PROBE_PI=$(command -v pi) node "$ROOT/tests/fixtures/fm-context-rollover-live.mjs"; then
  pass "Pi $PI_VERSION primary context rollover"
else
  fail "Pi $PI_VERSION primary context rollover failed"
fi
