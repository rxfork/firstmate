#!/usr/bin/env bash
# Token-free round trip with a real worker and a separate disposable terminal.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
[ "$(uname -s)" = Linux ] || { echo 'skip: local vessels require Linux'; exit 0; }
fm_live_gate default-on FM_PI_HELM_LIVE pi treehouse tmux python3
lab=$(fm_test_tmproot fm-pi-helm)
helm_round_trip() {
  python3 "$ROOT/tests/fixtures/fm-pi-helm.py" "$lab"
  pass 'helm crash, interrupted yield, and allstop/aheadfull preserve one steerable Pi session'
}
fm_test_run helm_round_trip
