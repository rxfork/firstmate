#!/usr/bin/env bash
# Usage errors stay concise and specific; explicit help retains the details.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

usage_is_scoped() {
  local output rc command
  for command in init check run open sail allstop aheadfull helm status list scuttle; do
    rc=0
    output=$(bash "$ROOT/bin/fm-anchor.sh" "$command" 2>&1) || rc=$?
    [ "$rc" -eq 2 ] || fail "$command: expected usage exit status"
    [ "$output" = "${output%%$'\n'*}" ] || fail "$command: expected one usage line"
    [[ "$output" = "Usage: fm-anchor.sh $command --anchor "* ]] || fail "$command: wrong usage"
    rc=0
    output=$(bash "$ROOT/bin/fm-anchor.sh" "$command" --anchor "$ROOT" --bogus 2>&1) || rc=$?
    [ "$rc" -eq 2 ] || fail "$command: invalid option did not fail with usage"
    [[ "$output" = "Usage: fm-anchor.sh $command --anchor "* ]] || fail "$command: invalid option printed unrelated usage"
  done
  for command in '' bogus; do
    rc=0
    output=$(bash "$ROOT/bin/fm-anchor.sh" "$command" 2>&1) || rc=$?
    [ "$rc" -eq 2 ] || fail 'missing or unknown command did not fail'
    [[ "$output" = Commands:* ]] || fail 'command list missing'
    [[ "$output" != *'Sailing requires'* ]] || fail 'error printed detailed help'
  done
  for command in -h --help; do
    output=$(bash "$ROOT/bin/fm-anchor.sh" "$command") || fail 'help failed'
    [[ "$output" = *'Sailing requires'* ]] || fail 'explicit help lost details'
    [[ "$output" = *'helm --anchor DIRECTORY'* ]] || fail 'explicit help lost Helm syntax'
    [[ "$output" = *'/yield returns the session'* ]] || fail 'explicit help lost Helm details'
  done
  pass 'usage errors are command-specific; explicit help includes details'
}

fm_test_run usage_is_scoped
