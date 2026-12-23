#!/usr/bin/env bash
set -eu
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

if [ "$(uname -s)" != Linux ] || ! command -v fish >/dev/null || ! command -v fzf >/dev/null; then
  printf 'skip: Fish integration requires Linux, fish and fzf\n'
  exit 0
fi

fish_integration() (
  local tmp
  tmp=$(fm_test_tmproot)
  mkdir "$tmp/bin" "$tmp/completions" "$tmp/anchor"
  ln -s "$ROOT/bin/firstmate" "$tmp/bin/firstmate"
  export PATH="$tmp/bin:$PATH" FZF_DEFAULT_OPTS='--filter=demo'
  git init --quiet "$tmp/work tree"
  cd "$tmp/anchor"
  env -i PATH="$PATH" HOME="$tmp" "$ROOT/bin/fm-anchor.sh" init --anchor "$PWD" --vessel ketch --agent pi >/dev/null
  fm_write_meta .firstmate/ketch/state/demo.meta "worktree=$tmp/work tree" branch=demo
  firstmate completion fish >"$tmp/completions/firstmate.fish"
  fish --no-config <<'FISH' || fail 'Fish initialization, vessel completion or station failed'
set --local tmp (path dirname -- "$PWD")
set --prepend fish_complete_path "$tmp/completions"
firstmate init fish | source
functions --query __firstmate_use_subcommand; and exit 1
complete --do-complete "firstmate station --vessel " | string match --quiet "ketch*"; or exit 1
complete --do-complete "firstmate --vessel=k" | string match --quiet -- "--vessel=ketch*"; or exit 1
firstmate station --help >/dev/null; or exit 1
firstmate --vessel ketch station; or exit 1
test "$PWD" = "$tmp/work tree"
FISH
  pass 'Fish loads completions on demand and station changes the calling shell directory'
)

fm_test_run fish_integration
