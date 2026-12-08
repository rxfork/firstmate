#!/usr/bin/env bash
# Exercise anchoring, simulated harbor transfers and the CLI launch contract.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
if [ "$(uname -s)" != Linux ]; then printf 'skip: local anchoring requires Linux\n'; exit 0; fi
TMP_ROOT=$(fm_test_tmproot fm-anchor)
ANCHOR_CLI="$ROOT/bin/fm-anchor.sh"
REAL_RSYNC=$(command -v rsync)

configure() {
  export FM_ANCHOR="$1" FM_VESSEL="${2:-flagship}" FM_HOME="$1/.firstmate/${2:-flagship}" FM_BACKEND=tmux
  export FM_CONFIG_OVERRIDE="$FM_HOME/config" FM_DATA_OVERRIDE="$FM_HOME/data"
  export FM_STATE_OVERRIDE="$FM_HOME/state" FM_PROJECTS_OVERRIDE="$FM_HOME/projects"
  export TREEHOUSE_ROOT="$FM_HOME/worktrees" NM_HOME="$FM_HOME/no-mistakes"
  export LAVISH_AXI_STATE_DIR="$FM_HOME/lavish-axi" PI_CODING_AGENT_SESSION_DIR="$FM_HOME/pi/sessions"
  export TMUX_TMPDIR="$FM_HOME/tmux" XDG_CACHE_HOME="$TMP_ROOT/host-cache"
}

host_xdg_paths_are_preserved() (
  local anchor="$TMP_ROOT/host-xdg" name
  mkdir -p "$anchor"
  configure "$anchor"
  for name in XDG_CACHE_HOME XDG_CONFIG_HOME XDG_DATA_HOME XDG_STATE_HOME XDG_RUNTIME_DIR; do
    export "$name=$TMP_ROOT/host-$name"
  done
  bash "$ANCHOR_CLI" init --anchor "$anchor" --agent pi >/dev/null
  bash "$ANCHOR_CLI" run --anchor "$anchor" -- bash -c '
    for name in XDG_CACHE_HOME XDG_CONFIG_HOME XDG_DATA_HOME XDG_STATE_HOME XDG_RUNTIME_DIR; do
      [ "${!name}" = "$1/host-$name" ] || exit 1
    done
  ' bash "$TMP_ROOT" || fail 'launch changed host XDG paths'
  jq -e '.options | has("XDG_CACHE_HOME") | not' "$anchor/.firstmate/flagship.json" >/dev/null || fail 'host cache was registered as vessel state'
  unset XDG_CACHE_HOME
  bash "$ANCHOR_CLI" run --anchor "$anchor" -- bash -c '[ -z "${XDG_CACHE_HOME+x}" ]' || fail 'launch set an absent cache path'
  pass 'launch preserves host XDG paths, including an unset cache path'
)

shell_startup_does_not_poison_sailing() (
  setup_harbors history-startup
  bash "$ANCHOR_CLI" init --anchor "$FM_ANCHOR" --agent pi >/dev/null
  printf 'portable work\n' > "$FM_HOME/projects/work"
  activate_harbor laptop
  export BASH_ENV="$TMP_ROOT/history-startup.bash"
  # shellcheck disable=SC2016
  printf '%s\n' 'if [ -n "${XDG_CACHE_HOME:-}" ]; then' \
    '  mkdir -p "$XDG_CACHE_HOME/bash"' \
    '  touch "$XDG_CACHE_HOME/bash/history"' 'fi' > "$BASH_ENV"
  touch "$FM_FIXTURE_WORLD/fail-copy"
  if printf 'y\ndesktop\n' | bash "$ANCHOR_CLI" open --anchor "$FM_ANCHOR" --agent pi -- touch "$TMP_ROOT/history-launched" >"$TMP_ROOT/history-error" 2>&1; then fail 'failed transfer launched work'; fi
  [ -e "$FM_ANCHOR/.firstmate/flagship.json" ] || fail 'shell startup blocked sailing before registration'
  [ ! -e "$TMP_ROOT/history-launched" ] || fail 'failed transfer executed the launch command'
  [ -f "$XDG_CACHE_HOME/bash/history" ] && [ ! -e "$FM_HOME/cache/bash/history" ] || fail 'history was redirected into the vessel'
  rm "$FM_FIXTURE_WORLD/fail-copy"
  printf 'r\n' | bash "$ANCHOR_CLI" open --anchor "$FM_ANCHOR" --agent pi -- touch "$TMP_ROOT/history-launched" >/dev/null || fail 'interrupted sailing could not retry'
  [ "$(< "$FM_HOME/projects/work")" = 'portable work' ] && [ -f "$TMP_ROOT/history-launched" ] || fail 'retry lost work or did not launch'
  pass 'shell startup retains host history and failed sailing can retry without cleanup'
)

interrupted_copy_can_retry_without_cleanup() (
  setup_harbors interrupted-copy
  local rc=0
  bash "$ANCHOR_CLI" init --anchor "$FM_ANCHOR" --agent pi >/dev/null
  printf 'portable work\n' > "$FM_HOME/projects/work"
  activate_harbor laptop
  touch "$FM_FIXTURE_WORLD/interrupt-copy"
  bash "$ANCHOR_CLI" open --anchor "$FM_ANCHOR" --agent pi -- touch "$TMP_ROOT/interrupted-launched" <<< $'y\ndesktop' >"$TMP_ROOT/interrupted-output" 2>&1 || rc=$?
  [ "$rc" -eq 130 ] || fail "copy interruption did not return 130: $rc"
  [ ! -e "$TMP_ROOT/interrupted-launched" ] || fail 'interrupted transfer launched work'
  jq -e '.anchored == false and .sailing_to == "laptop"' "$FM_ANCHOR/.firstmate/flagship.json" >/dev/null || fail 'interruption lost the retryable arrival'
  [ "$(< "$FM_HOME/projects/work")" = 'portable work' ] || fail 'interruption fixture did not copy real payload'
  rm "$FM_FIXTURE_WORLD/interrupt-copy"
  printf 'r\n' | bash "$ANCHOR_CLI" open --anchor "$FM_ANCHOR" --agent pi -- touch "$TMP_ROOT/interrupted-launched" >/dev/null || fail 'interrupted copy could not reopen and retry'
  [ -f "$TMP_ROOT/interrupted-launched" ] || fail 'retry did not launch after arrival'
  pass 'SIGINT during copying leaves an inactive registered arrival that reopening retries without cleanup'
)

legacy_cache_records_remain_usable() (
  local anchor="$TMP_ROOT/legacy-cache"
  mkdir -p "$anchor"
  configure "$anchor"
  bash "$ANCHOR_CLI" init --anchor "$anchor" --agent pi >/dev/null
  jq --arg cache "$FM_HOME/cache" '.options.XDG_CACHE_HOME = $cache' "$anchor/.firstmate/flagship.json" > "$TMP_ROOT/legacy-record"
  mv "$TMP_ROOT/legacy-record" "$anchor/.firstmate/flagship.json"
  cp "$anchor/.firstmate/flagship.json" "$TMP_ROOT/legacy-before"
  bash "$ANCHOR_CLI" run --anchor "$anchor" -- bash -c '[ "$XDG_CACHE_HOME" = "$1" ]' bash "$XDG_CACHE_HOME" || fail 'legacy cache option blocked launch or changed host cache'
  cmp -s "$TMP_ROOT/legacy-before" "$anchor/.firstmate/flagship.json" || fail 'launch silently rewrote a legacy record'
  jq '.options.XDG_CACHE_HOME = "/outside"' "$anchor/.firstmate/flagship.json" > "$TMP_ROOT/legacy-invalid"
  mv "$TMP_ROOT/legacy-invalid" "$anchor/.firstmate/flagship.json"
  if bash "$ANCHOR_CLI" check --anchor "$anchor" >/dev/null 2>&1; then fail 'invalid legacy cache option was accepted'; fi
  pass 'valid old cache records launch without redirecting host paths or silently rewriting metadata'
)

interrupted_initialization_resumes() (
  local phase anchor fakebin="$TMP_ROOT/init-interrupt-bin"
  mkdir -p "$fakebin"
  export FM_TEST_REAL_PYTHON
  FM_TEST_REAL_PYTHON=$(command -v python3)
  # shellcheck disable=SC2016
  printf '#!/bin/sh\nexec "$FM_TEST_REAL_PYTHON" "%s/tests/fixtures/fm-vessel-init-interrupt.py" "$@"\n' "$ROOT" > "$fakebin/python3"
  chmod +x "$fakebin/python3"
  for phase in before-payload after-backend after-record; do
    anchor="$TMP_ROOT/init-$phase"
    mkdir -p "$anchor"
    configure "$anchor"
    if FM_TEST_INIT_INTERRUPT="$phase" PATH="$fakebin:$PATH" bash "$ANCHOR_CLI" init --anchor "$anchor" --agent pi >"$TMP_ROOT/init-error" 2>&1; then fail "interrupted initialization succeeded: $phase"; fi
    [ -f "$anchor/.firstmate/flagship.init.json" ] || fail "initialization did not reserve recoverable state: $phase"
    cp "$anchor/.firstmate/flagship.init.json" "$TMP_ROOT/init-reservation"
    if bash "$ANCHOR_CLI" run --anchor "$anchor" -- touch "$TMP_ROOT/init-forbidden" >/dev/null 2>&1; then fail 'unfinished initialization launched work'; fi
    bash "$ANCHOR_CLI" open --anchor "$anchor" --agent pi -- touch "$TMP_ROOT/init-resumed" </dev/null >/dev/null || fail "opening did not resume initialization: $phase"
    [ ! -e "$anchor/.firstmate/flagship.init.json" ] && [ -f "$TMP_ROOT/init-resumed" ] || fail 'resumed initialization did not finish'
    cmp -s "$TMP_ROOT/init-reservation" "$anchor/.firstmate/flagship.json" || fail 'initialization changed vessel identity while resuming'
    [ "$(< "$FM_CONFIG_OVERRIDE/backend")" = tmux ] && [ "$(< "$NM_HOME/config.yaml")" = 'agent: "pi"' ] || fail 'initialization lost default configuration'
  done
  pass 'initialization reserves its identity before payload writes and opening resumes interruptions without adopting unrelated state'
)

projects_use_main_then_master_or_skip() (
  local anchor="$TMP_ROOT/branch-selection" project branch
  mkdir -p "$anchor"
  configure "$anchor"
  for project in both legacy unsupported; do
    branch=main
    [ "$project" != legacy ] || branch=master
    [ "$project" != unsupported ] || branch=trunk
    git init -qb "$branch" "$anchor/$project"
    git -C "$anchor/$project" remote add origin "https://example.invalid/$project.git"
    printf '%s\n' "$branch" > "$anchor/$project/file"
    git -C "$anchor/$project" add file
    git -c core.hooksPath=/dev/null -c user.name=Fixture -c user.email=fixture@example.invalid -C "$anchor/$project" commit -qm initial
  done
  git -C "$anchor/both" branch master
  printf 'n\ny\n' | bash "$ANCHOR_CLI" open --anchor "$anchor" --agent pi -- touch "$TMP_ROOT/branches-launched" >"$TMP_ROOT/branches-output" 2>&1 || fail 'branch fallback blocked opening'
  [ -f "$TMP_ROOT/branches-launched" ] || fail 'branch provisioning prevented launch'
  [ "$(git -C "$FM_PROJECTS_OVERRIDE/both" branch --show-current)" = main ] || fail 'main was not preferred'
  [ "$(git -C "$FM_PROJECTS_OVERRIDE/legacy" branch --show-current)" = master ] || fail 'master fallback was not used'
  [ "$(git -C "$FM_PROJECTS_OVERRIDE/legacy" config branch.master.remote)" = origin ] || fail 'master did not track origin'
  [ "$(git -C "$FM_PROJECTS_OVERRIDE/legacy" config remote.origin.fetch)" = '+refs/heads/master:refs/remotes/origin/master' ] || fail 'master fetch was not branch-limited'
  [ ! -e "$FM_PROJECTS_OVERRIDE/unsupported" ] || fail 'a repository without main/master was cloned'
  rg -q 'skipping unsupported: no local main or master branch' "$TMP_ROOT/branches-output" || fail 'skipped branch was not explained'
  printf 'travelling changes\n' > "$FM_PROJECTS_OVERRIDE/legacy/file"
  bash "$ANCHOR_CLI" open --anchor "$anchor" --agent pi -- true </dev/null >/dev/null || fail 'reopening failed'
  [ "$(< "$FM_PROJECTS_OVERRIDE/legacy/file")" = 'travelling changes' ] || fail 'reopening replaced existing work'
  pass 'automatic provisioning prefers main, falls back to master, skips other branches and preserves existing clones'
)

sailing_can_cancel_without_losing_work() (
  setup_harbors cancel-sail
  bash "$ANCHOR_CLI" init --anchor "$FM_ANCHOR" --agent pi >/dev/null
  printf 'source work\n' > "$FM_HOME/projects/work"
  activate_harbor laptop
  touch "$FM_FIXTURE_WORLD/fail-copy"
  if bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --from desktop >/dev/null 2>&1; then fail 'copy failure unexpectedly succeeded'; fi
  activate_harbor desktop
  touch "$FM_FIXTURE_WORLD/laptop.no-inbound"
  cp "$FM_ANCHOR/.firstmate/flagship.json" "$TMP_ROOT/cancel-before"
  if bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --cancel >/dev/null 2>&1; then fail 'unreachable destination allowed cancellation'; fi
  cmp -s "$TMP_ROOT/cancel-before" "$FM_ANCHOR/.firstmate/flagship.json" || fail 'failed cancellation changed source ownership'
  rm "$FM_FIXTURE_WORLD/laptop.no-inbound"
  exec 8>> "$FM_FIXTURE_WORLD/hosts/laptop/anchor/.firstmate/flagship.lock"
  flock -n 8
  if bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --cancel >/dev/null 2>&1; then fail 'busy destination allowed cancellation'; fi
  exec 8>&-
  cmp -s "$TMP_ROOT/cancel-before" "$FM_ANCHOR/.firstmate/flagship.json" || fail 'busy destination changed source ownership'
  cp "$FM_FIXTURE_WORLD/hosts/laptop/anchor/.firstmate/flagship.json" "$TMP_ROOT/cancel-destination"
  jq '.vessel_id = "00000000-0000-0000-0000-000000000000"' "$TMP_ROOT/cancel-destination" > "$FM_FIXTURE_WORLD/hosts/laptop/anchor/.firstmate/flagship.json"
  if bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --cancel >/dev/null 2>&1; then fail 'unrelated destination allowed cancellation'; fi
  cmp -s "$TMP_ROOT/cancel-before" "$FM_ANCHOR/.firstmate/flagship.json" || fail 'unrelated destination changed source ownership'
  cp "$TMP_ROOT/cancel-destination" "$FM_FIXTURE_WORLD/hosts/laptop/anchor/.firstmate/flagship.json"
  touch "$FM_FIXTURE_WORLD/laptop.fail-cancel-after"
  if bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --cancel >/dev/null 2>&1; then fail 'lost cancellation acknowledgement reanchored the source'; fi
  cmp -s "$TMP_ROOT/cancel-before" "$FM_ANCHOR/.firstmate/flagship.json" || fail 'lost cancellation acknowledgement changed source ownership'
  rm "$FM_FIXTURE_WORLD/laptop.fail-cancel-after"
  bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --cancel >/dev/null || fail 'cancellation could not retry after a lost acknowledgement'
  bash "$ANCHOR_CLI" open --anchor "$FM_ANCHOR" --agent pi -- true </dev/null >/dev/null || fail 'source could not reopen after cancellation'
  [ "$(< "$FM_HOME/projects/work")" = 'source work' ] || fail 'cancellation changed source work'
  jq -e '.anchored and (has("sailing_to") | not)' "$FM_ANCHOR/.firstmate/flagship.json" >/dev/null || fail 'cancellation did not reanchor source'
  jq -e '.anchored == false and .last_known_harbor == "desktop" and (has("sailing_to") | not)' "$FM_FIXTURE_WORLD/hosts/laptop/anchor/.firstmate/flagship.json" >/dev/null || fail 'destination arrival was not revoked'
  rm "$FM_FIXTURE_WORLD/fail-copy"
  activate_harbor laptop
  bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" >/dev/null || fail 'a cancelled destination could not sail again'
  [ "$(< "$FM_HOME/projects/work")" = 'source work' ] || fail 'sailing after cancellation lost work'
  activate_harbor desktop
  if bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --cancel >/dev/null 2>&1; then fail 'cancellation duplicated an active destination'; fi
  pass 'cancellation verifies and revokes the destination, retries lost acknowledgements, preserves work and refuses an active arrival'
)

source_stop_refusal_can_cancel_before_registration() (
  setup_harbors cancel-before-copy
  bash "$ANCHOR_CLI" init --anchor "$FM_ANCHOR" --agent pi >/dev/null
  printf '#!/bin/sh\nexit 77\n' > "$FM_FIXTURE_WORLD/fakebin/no-mistakes"
  chmod +x "$FM_FIXTURE_WORLD/fakebin/no-mistakes"
  activate_harbor laptop
  if bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --from desktop >/dev/null 2>&1; then fail 'refused source stop unexpectedly sailed'; fi
  [ ! -e "$FM_ANCHOR/.firstmate/flagship.json" ] && [ ! -e "$FM_FIXTURE_WORLD/copies" ] || fail 'stop refusal registered or copied an arrival'
  activate_harbor desktop
  bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --cancel >/dev/null || fail 'a source stop refusal could not cancel before destination registration'
  bash "$ANCHOR_CLI" open --anchor "$FM_ANCHOR" --agent pi -- true </dev/null >/dev/null || fail 'source could not reopen after a refused stop was cancelled'
  pass 'a refused source stop can be cancelled safely before any destination registration or copying'
)

cancellation_revokes_delayed_activation() (
  setup_harbors cancel-activation
  bash "$ANCHOR_CLI" init --anchor "$FM_ANCHOR" --agent pi >/dev/null
  printf 'source work\n' > "$FM_HOME/projects/work"
  touch "$FM_FIXTURE_WORLD/laptop.fail-activate"
  if bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --to laptop >/dev/null 2>&1; then fail 'activation failure unexpectedly succeeded'; fi
  jq -n --slurpfile source "$FM_ANCHOR/.firstmate/flagship.json" --slurpfile expected "$FM_FIXTURE_WORLD/hosts/laptop/anchor/.firstmate/flagship.json" '{source:$source[0],expected:$expected[0]}' > "$TMP_ROOT/delayed-activation"
  bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --cancel >/dev/null || fail 'an unactivated committed arrival could not cancel'
  activate_harbor laptop
  if bash "$ANCHOR_CLI" _peer --anchor "$FM_ANCHOR" --op activate < "$TMP_ROOT/delayed-activation" >/dev/null 2>&1; then fail 'a delayed activation survived cancellation'; fi
  [ "$(< "$FM_HOME/projects/work")" = 'source work' ] || fail 'cancellation deleted partial destination data'
  activate_harbor desktop
  printf 'new source work\n' > "$FM_HOME/projects/work"
  rm "$FM_FIXTURE_WORLD/laptop.fail-activate"
  touch "$FM_FIXTURE_WORLD/fail-copy"
  if bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --to laptop >/dev/null 2>&1; then fail 'new copy failure unexpectedly succeeded'; fi
  activate_harbor laptop
  if bash "$ANCHOR_CLI" _peer --anchor "$FM_ANCHOR" --op activate < "$TMP_ROOT/delayed-activation" >/dev/null 2>&1; then fail 'old activation enabled a later transfer before copying'; fi
  jq -e '.anchored == false' "$FM_ANCHOR/.firstmate/flagship.json" >/dev/null || fail 'stale activation changed arrival ownership'
  rm "$FM_FIXTURE_WORLD/fail-copy"
  activate_harbor desktop
  bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --to laptop >/dev/null || fail 'new transfer could not finish after rejecting stale activation'
  activate_harbor laptop
  [ "$(< "$FM_HOME/projects/work")" = 'new source work' ] || fail 'new transfer lost current source work'
  pass 'cancellation invalidates delayed activation even after a new transfer to the same destination begins'
)

opening_offers_sailing_recovery() (
  local scenario side choice input rc marker
  for scenario in source:r source:c destination:r destination:c source:q destination:eof committed:c committed-destination:c; do
    side=${scenario%:*}
    choice=${scenario#*:}
    setup_harbors "open-recovery-$side-$choice"
    bash "$ANCHOR_CLI" init --anchor "$FM_ANCHOR" --agent pi >/dev/null
    printf 'source work\n' > "$FM_HOME/projects/work"
    if [[ "$side" = committed* ]]; then
      touch "$FM_FIXTURE_WORLD/laptop.fail-activate"
      if bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --to laptop >/dev/null 2>&1; then fail 'activation failure unexpectedly succeeded'; fi
      rm "$FM_FIXTURE_WORLD/laptop.fail-activate"
      [ "$side" != committed-destination ] || activate_harbor laptop
    else
      activate_harbor laptop
      touch "$FM_FIXTURE_WORLD/fail-copy"
      if bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --from desktop >/dev/null 2>&1; then fail 'copy failure unexpectedly succeeded'; fi
      rm "$FM_FIXTURE_WORLD/fail-copy"
      [ "$side" != source ] || activate_harbor desktop
    fi
    marker="$TMP_ROOT/recovery-launched-$side-$choice"
    cp "$FM_ANCHOR/.firstmate/flagship.json" "$TMP_ROOT/recovery-before"
    input="$choice"$'\n'
    [ "$choice" != eof ] || input=''
    rc=0
    printf '%s' "$input" | bash "$ANCHOR_CLI" open --anchor "$FM_ANCHOR" --agent pi -- touch "$marker" >"$TMP_ROOT/recovery-output" 2>"$TMP_ROOT/recovery-prompt" || rc=$?
    rg -q '\[r\]esume sailing, \[c\]ancel transfer, or \[q\]uit' "$TMP_ROOT/recovery-prompt" || fail "opening did not offer recovery: $scenario"
    case "$scenario" in
      source:q|destination:eof)
        [ "$rc" -ne 0 ] && [ ! -e "$marker" ] || fail 'quitting recovery launched work'
        cmp -s "$TMP_ROOT/recovery-before" "$FM_ANCHOR/.firstmate/flagship.json" || fail 'quitting recovery changed ownership'
        ;;
      source:r|destination:c|committed-destination:c)
        [ "$rc" -eq 0 ] && [ ! -e "$marker" ] || fail "recovery launched at the wrong harbor: $scenario"
        jq -e '.anchored == false' "$FM_ANCHOR/.firstmate/flagship.json" >/dev/null || fail 'an inactive local copy became active'
        ;;
      *)
        [ "$rc" -eq 0 ] && [ -f "$marker" ] || fail "recovery did not reopen here: $scenario (exit $rc): $(< "$TMP_ROOT/recovery-prompt") $(< "$TMP_ROOT/recovery-output")"
        jq -e '.anchored' "$FM_ANCHOR/.firstmate/flagship.json" >/dev/null || fail 'recovery did not activate the local vessel'
        ;;
    esac
  done
  for args in '--cancel --to laptop' '--cancel --from desktop' '--cancel --cancel'; do
    # Deliberate splitting supplies conflicting sail options.
    # shellcheck disable=SC2086
    if bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" $args >/dev/null 2>&1; then fail 'conflicting cancellation options were accepted'; fi
  done
  pass 'ordinary reopening offers resume, cancel or quit at either harbor, including committed arrivals, without launching an inactive copy'
)

opening_initializes_and_preserves_runtime_arguments() (
  local anchor="$TMP_ROOT/open anchor" rc=0
  mkdir -p "$anchor"
  configure "$anchor" red
  printf 'n\ny\n' | bash "$ANCHOR_CLI" open --anchor "$anchor" --vessel red --agent pi -- bash -c '
    [ "$FM_VESSEL" = red ] && [ "$FM_HOME" = "$FM_ANCHOR/.firstmate/red" ] || exit 99
    printf "%s\\0" "$@" > "$1"
    exit 37
  ' bash "$TMP_ROOT/open-argv" 'a model' '' 'literal ; argument' >"$TMP_ROOT/open-output" 2>"$TMP_ROOT/open-prompts" || rc=$?
  [ "$rc" -eq 37 ] || fail 'opening changed the command exit status or omitted runtime paths'
  printf '%s\0' "$TMP_ROOT/open-argv" 'a model' '' 'literal ; argument' > "$TMP_ROOT/open-expected"
  cmp -s "$TMP_ROOT/open-argv" "$TMP_ROOT/open-expected" || fail 'opening changed runtime arguments'
  [ ! -s "$TMP_ROOT/open-output" ] || fail 'opening wrote prompts or metadata to runtime stdout'
  rg -q 'Anchor a new vessel named red' "$TMP_ROOT/open-prompts" || fail 'opening did not ask before initialization'
  [ "$(< "$FM_HOME/no-mistakes/config.yaml")" = 'agent: "pi"' ] || fail 'opening did not initialize the selected agent'
  bash "$ANCHOR_CLI" open --anchor "$anchor" --vessel red --agent pi -- touch "$TMP_ROOT/reopened" </dev/null >/dev/null || fail 'an existing local vessel needed another prompt'
  [ -f "$TMP_ROOT/reopened" ] || fail 'reopening did not run the command'
  pass 'opening initializes only with consent, exports runtime paths and preserves command argv and status'
)

opening_refusals_do_not_launch_or_adopt_state() (
  local anchor="$TMP_ROOT/open refusals" input
  mkdir -p "$anchor"
  configure "$anchor"
  for input in '' $'n\nn\n' $'y\n\n'; do
    if printf '%s' "$input" | bash "$ANCHOR_CLI" open --anchor "$anchor" --agent pi -- touch "$TMP_ROOT/open-forbidden" >/dev/null 2>&1; then fail 'declined or incomplete opening started work'; fi
    [ ! -e "$anchor/.firstmate" ] || fail 'declined or incomplete opening created state'
  done
  if bash "$ANCHOR_CLI" open --anchor "$anchor" --agent pi -- touch "$TMP_ROOT/open-forbidden" --vessel ../escape </dev/null >"$TMP_ROOT/open-eof" 2>&1; then fail 'EOF started work'; fi
  rg -q 'Sail vessel flagship' "$TMP_ROOT/open-eof" || fail 'runtime arguments were parsed as launcher options'
  for input in '--agent' '--agent pi' '--agent pi --'; do
    # Deliberate word splitting supplies malformed argument lists.
    # shellcheck disable=SC2086
    if bash "$ANCHOR_CLI" open --anchor "$anchor" $input </dev/null >/dev/null 2>&1; then fail 'opening accepted an incomplete command'; fi
  done
  if bash "$ANCHOR_CLI" open --anchor "$anchor" --vessel ../escape --agent pi -- true </dev/null >/dev/null 2>&1; then fail 'opening accepted an unsafe vessel name'; fi
  mkdir -p "$FM_HOME"
  printf 'keep\n' > "$FM_HOME/work"
  if printf 'n\ny\n' | bash "$ANCHOR_CLI" open --anchor "$anchor" --agent pi -- touch "$TMP_ROOT/open-forbidden" >/dev/null 2>&1; then fail 'opening adopted unregistered work'; fi
  [ "$(< "$FM_HOME/work")" = keep ] && [ ! -e "$TMP_ROOT/open-forbidden" ] || fail 'refused opening changed work or launched its command'
  pass 'opening preserves validation and refuses EOF, cancellation and unregistered work without launching'
)

opening_sails_new_and_registered_vessels() (
  setup_harbors open-sailing
  bash "$ANCHOR_CLI" init --anchor "$FM_ANCHOR" --agent pi >/dev/null
  printf 'portable work\n' > "$FM_HOME/projects/work"
  activate_harbor laptop
  printf 'y\ndesktop\n' | bash "$ANCHOR_CLI" open --anchor "$FM_ANCHOR" --agent pi -- touch "$FM_HOME/opened" >/dev/null || fail 'opening did not pull the requested vessel'
  [ "$(< "$FM_HOME/projects/work")" = 'portable work' ] && [ -f "$FM_HOME/opened" ] || fail 'opening lost sailing data or did not start its command'
  printf 'updated work\n' > "$FM_HOME/projects/work"
  activate_harbor desktop
  bash "$ANCHOR_CLI" open --anchor "$FM_ANCHOR" --agent pi -- touch "$FM_HOME/reopened" </dev/null >/dev/null || fail 'opening did not follow a registered vessel to its current harbor'
  [ "$(< "$FM_HOME/projects/work")" = 'updated work' ] && [ -f "$FM_HOME/reopened" ] || fail 'opening ran before the latest vessel arrived'
  activate_harbor third
  touch "$FM_FIXTURE_WORLD/fail-copy"
  if printf 'y\ndesktop\n' | bash "$ANCHOR_CLI" open --anchor "$FM_ANCHOR" --agent pi -- touch "$TMP_ROOT/open-copy-forbidden" >/dev/null 2>&1; then fail 'opening ignored a failed copy'; fi
  [ ! -e "$TMP_ROOT/open-copy-forbidden" ] || fail 'failed sailing started the command'
  pass 'opening selects initialization or sailing in core and never launches after a failed transfer'
)

interactive_scuttling_requires_exact_confirmation() (
  local anchor="$TMP_ROOT/interactive scuttle" answer
  mkdir -p "$anchor"
  configure "$anchor"
  bash "$ANCHOR_CLI" init --anchor "$anchor" --agent pi >/dev/null
  printf 'keep\n' > "$FM_HOME/work"
  for answer in '' $'scuttle\n' $'no\n'; do
    if printf '%s' "$answer" | bash "$ANCHOR_CLI" scuttle --anchor "$anchor" --interactive >/dev/null 2>&1; then fail 'interactive scuttle accepted EOF or an incorrect confirmation'; fi
    [ "$(< "$FM_HOME/work")" = keep ] || fail 'cancelled scuttle deleted work'
  done
  printf 'SCUTTLE\n' | bash "$ANCHOR_CLI" scuttle --anchor "$anchor" --interactive >"$TMP_ROOT/interactive-result" 2>"$TMP_ROOT/interactive-warning"
  rg -q 'ALL vessel repositories, uncommitted work and session history' "$TMP_ROOT/interactive-warning" || fail 'interactive scuttle hid the destructive scope'
  [ ! -e "$FM_HOME" ] && [ ! -e "$anchor/.firstmate/flagship.json" ] || fail 'confirmed interactive scuttle left the vessel'
  pass 'interactive scuttle warns and requires exact typed consent before the existing deletion path'
)

named_vessels_are_independent() (
  local anchor="$TMP_ROOT/names" writer
  mkdir -p "$anchor"
  [ -z "$(bash "$ANCHOR_CLI" list --anchor "$anchor")" ] || fail 'empty anchor listed a vessel'
  [ ! -e "$anchor/.firstmate" ] || fail 'listing created vessel state'
  configure "$anchor"
  bash "$ANCHOR_CLI" init --anchor "$anchor" --agent pi >/dev/null
  cp "$anchor/.firstmate/flagship.json" "$TMP_ROOT/flagship-record"
  [ "$FM_HOME" = "$anchor/.firstmate/flagship" ] || fail 'default vessel is not flagship'
  exec 8> "$anchor/.firstmate/flagship.lock"
  flock -n 8
  configure "$anchor" redder
  bash "$ANCHOR_CLI" init --anchor "$anchor" --vessel redder --agent pi >/dev/null
  cp "$anchor/.firstmate/redder.json" "$TMP_ROOT/redder-record"
  (cd "$FM_PROJECTS_OVERRIDE"; exec sleep 120) &
  writer=$!
  trap 'kill "$writer" 2>/dev/null || true; wait "$writer" 2>/dev/null || true' EXIT
  configure "$anchor" red
  bash "$ANCHOR_CLI" init --anchor "$anchor" --vessel red --agent pi > "$TMP_ROOT/red-record"
  [ "$(jq -r .vessel_id "$TMP_ROOT/red-record")" != "$(jq -r .vessel_id "$TMP_ROOT/flagship-record")" ] || fail 'named vessels shared an identity'
  [ "$(bash "$ANCHOR_CLI" list --anchor "$anchor")" = $'flagship\nred\nredder' ] || fail 'listing did not include all registered vessel names'
  bash "$ANCHOR_CLI" run --anchor "$anchor" --vessel red -- bash -c '
    [ "$FM_VESSEL" = red ] && [ "$FM_HOME" = "$FM_ANCHOR/.firstmate/red" ] &&
    [ "$NM_HOME" = "$FM_HOME/no-mistakes" ] && [ "$TMUX_TMPDIR" = "$FM_HOME/tmux" ] &&
    [ "$PI_CODING_AGENT_SESSION_DIR" = "$FM_HOME/pi/sessions" ]
  ' || fail 'named launch exported another vessel configuration'
  bash "$ANCHOR_CLI" status --anchor "$anchor" --vessel red | jq -e --argjson pid "$writer" '.processes | all(.pid != $pid)' >/dev/null || fail 'a sibling vessel was counted as red work'
  bash "$ANCHOR_CLI" allstop --anchor "$anchor" --vessel red >/dev/null || fail 'stopping red was blocked by sibling work'
  bash "$ANCHOR_CLI" scuttle --anchor "$anchor" --vessel red --confirm >/dev/null || fail 'scuttle was blocked by a sibling lock or process'
  kill -0 "$writer" || fail 'stopping red killed sibling work'
  cmp -s "$TMP_ROOT/flagship-record" "$anchor/.firstmate/flagship.json" || fail 'red operation changed flagship'
  cmp -s "$TMP_ROOT/redder-record" "$anchor/.firstmate/redder.json" || fail 'red operation changed redder'
  [ ! -e "$FM_HOME" ] && [ ! -e "$anchor/.firstmate/red.json" ] && [ ! -e "$anchor/.firstmate/red.lock" ] || fail 'red scuttle left its files'
  [ "$(bash "$ANCHOR_CLI" list --anchor "$anchor")" = $'flagship\nredder' ] || fail 'scuttle changed sibling registration'
  [ -d "$anchor/.firstmate" ] || fail 'scuttle removed the vessel container'
  kill "$writer"
  wait "$writer" 2>/dev/null || true
  trap - EXIT
  exec 8>&-
  pass 'named vessels have independent identities, environments, locks, inventories and scuttling; listing is local and read-only'
)

vessel_names_and_layout_are_validated() (
  local anchor="$TMP_ROOT/name-validation" name
  mkdir -p "$anchor"
  configure "$anchor"
  for name in '' . .. '../escape' 'red/blue' 'RED' 'red.json' '-red' "$(printf '%065d' 0)"; do
    if bash "$ANCHOR_CLI" init --anchor "$anchor" --vessel "$name" --agent pi >/dev/null 2>&1; then fail "invalid vessel name accepted: $name"; fi
  done
  [ ! -e "$anchor/.firstmate" ] || fail 'invalid names created state'
  ln -s "$TMP_ROOT" "$anchor/.firstmate"
  if bash "$ANCHOR_CLI" init --anchor "$anchor" --agent pi >/dev/null 2>&1; then fail 'container symlink was accepted'; fi
  rm "$anchor/.firstmate"
  bash "$ANCHOR_CLI" init --anchor "$anchor" --agent pi > "$TMP_ROOT/valid-flagship"
  configure "$anchor" red
  bash "$ANCHOR_CLI" init --anchor "$anchor" --vessel red --agent pi >/dev/null
  cp "$TMP_ROOT/valid-flagship" "$anchor/.firstmate/red.json"
  if bash "$ANCHOR_CLI" check --anchor "$anchor" --vessel red >/dev/null 2>&1; then fail 'record from another name was accepted'; fi
  pass 'unsafe names, symlink containers and cross-name records refuse'
)

named_vessels_sail_independently() (
  setup_harbors named-sailing
  bash "$ANCHOR_CLI" init --anchor "$FM_ANCHOR" --agent pi >/dev/null
  cp "$FM_ANCHOR/.firstmate/flagship.json" "$FM_FIXTURE_WORLD/flagship"
  printf 'flagship work\n' > "$FM_HOME/projects/work"
  activate_harbor laptop
  configure "$FM_ANCHOR" blue
  bash "$ANCHOR_CLI" init --anchor "$FM_ANCHOR" --vessel blue --agent pi >/dev/null
  cp "$FM_ANCHOR/.firstmate/blue.json" "$FM_FIXTURE_WORLD/blue"
  printf 'blue work\n' > "$FM_HOME/projects/work"
  activate_harbor desktop
  configure "$FM_ANCHOR" red
  bash "$ANCHOR_CLI" init --anchor "$FM_ANCHOR" --vessel red --agent pi > "$FM_FIXTURE_WORLD/red"
  printf 'red work\n' > "$FM_HOME/projects/work"
  bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --vessel red --to laptop >/dev/null
  cmp -s "$FM_FIXTURE_WORLD/flagship" "$FM_ANCHOR/.firstmate/flagship.json" || fail 'push changed source flagship'
  cmp -s "$FM_FIXTURE_WORLD/blue" "$FM_FIXTURE_WORLD/hosts/laptop/anchor/.firstmate/blue.json" || fail 'push changed destination blue'
  activate_harbor laptop
  bash "$ANCHOR_CLI" check --anchor "$FM_ANCHOR" --vessel red >/dev/null || fail 'pushed red is unavailable'
  [ "$(< "$FM_HOME/projects/work")" = 'red work' ] || fail 'red did not sail'
  printf 'new red work\n' > "$FM_HOME/projects/work"
  activate_harbor desktop
  bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --vessel red --from laptop >/dev/null
  [ "$(< "$FM_HOME/projects/work")" = 'new red work' ] || fail 'pull selected another vessel'
  [ "$(< "$FM_ANCHOR/.firstmate/flagship/projects/work")" = 'flagship work' ] || fail 'sailing changed flagship data'
  [ "$(< "$FM_FIXTURE_WORLD/hosts/laptop/anchor/.firstmate/blue/projects/work")" = 'blue work' ] || fail 'sailing changed blue data'
  cmp -s "$FM_FIXTURE_WORLD/blue" "$FM_FIXTURE_WORLD/hosts/laptop/anchor/.firstmate/blue.json" || fail 'pull changed blue ownership'
  jq -e --arg id "$(jq -r .vessel_id "$FM_FIXTURE_WORLD/red")" '.vessel_id == $id and .anchored' "$FM_ANCHOR/.firstmate/red.json" >/dev/null || fail 'named sailing changed identity'
  pass 'named push and pull leave independent vessels active at both harbors with their data unchanged'
)

unanchored_launch_is_refused() (
  local anchor="$TMP_ROOT/not anchored"
  mkdir -p "$anchor"
  configure "$anchor"
  if bash "$ANCHOR_CLI" run --anchor "$anchor" -- touch "$TMP_ROOT/launched" >/dev/null 2>&1; then fail 'unanchored runtime started'; fi
  [ ! -e "$TMP_ROOT/launched" ] && [ ! -e "$FM_HOME" ] || fail 'refused launch created runtime state'
  pass 'an unanchored vessel cannot start work'
)

local_anchor_records_options_and_preserves_argv() (
  local anchor="$TMP_ROOT/local anchor" result rc=0
  mkdir -p "$anchor"
  configure "$anchor"
  result=$(bash "$ANCHOR_CLI" init --anchor "$anchor" --agent pi)
  jq -e --arg anchor "$anchor" --arg harbor "$(uname -n | tr '[:upper:]' '[:lower:]')" '.version == 2 and (.vessel_id | length > 0) and .anchored == true and .anchor == $anchor and .harbor == $harbor and .last_known_harbor == $harbor and .known_harbors == [$harbor] and .backend == "tmux"' <<< "$result" >/dev/null || fail 'anchor identity was not recorded'
  [ "$(< "$FM_CONFIG_OVERRIDE/backend")" = tmux ] || fail 'selected backend was not initialized'
  jq -e --arg home "$FM_HOME" '.options.FM_HOME == $home' "$anchor/.firstmate/flagship.json" >/dev/null || fail 'boarding paths were not snapshotted'
  bash "$ANCHOR_CLI" run --anchor "$anchor" -- bash -c 'printf "%s\0" "$@" > "$1"; exit 37' bash "$TMP_ROOT/argv" 'a model' '' 'literal ; argument' || rc=$?
  [ "$rc" -eq 37 ] || fail 'runtime status changed'
  printf '%s\0' "$TMP_ROOT/argv" 'a model' '' 'literal ; argument' > "$TMP_ROOT/expected"
  cmp -s "$TMP_ROOT/argv" "$TMP_ROOT/expected" || fail 'runtime arguments changed'
  ln -s "$anchor" "$TMP_ROOT/alias"
  bash "$ANCHOR_CLI" check --anchor "$TMP_ROOT/alias" >/dev/null || fail 'physical anchor alias was rejected'
  pass 'local anchoring records physical configuration and preserves command argv and status'
)

boarding_gate_never_repairs_metadata() (
  local anchor="$TMP_ROOT/gated" mode
  mkdir -p "$anchor"
  configure "$anchor"
  bash "$ANCHOR_CLI" init --anchor "$anchor" --agent pi > "$TMP_ROOT/registered"
  for mode in raised foreign multiple-records missing-identity unsupported-schema; do
    case "$mode" in
      raised) jq '.anchored=false' "$TMP_ROOT/registered" > "$anchor/.firstmate/flagship.json" ;;
      foreign) jq '.harbor="another-harbor"' "$TMP_ROOT/registered" > "$anchor/.firstmate/flagship.json" ;;
      missing-identity) jq 'del(.vessel_id)' "$TMP_ROOT/registered" > "$anchor/.firstmate/flagship.json" ;;
      unsupported-schema) jq '.version=999' "$TMP_ROOT/registered" > "$anchor/.firstmate/flagship.json" ;;
      multiple-records) { jq '.anchored=false' "$TMP_ROOT/registered"; printf '%s\n' "$(< "$TMP_ROOT/registered")"; } > "$anchor/.firstmate/flagship.json" ;;
    esac
    cp "$anchor/.firstmate/flagship.json" "$TMP_ROOT/before"
    if bash "$ANCHOR_CLI" run --anchor "$anchor" -- touch "$TMP_ROOT/forbidden" >/dev/null 2>&1; then fail "$mode vessel started work"; fi
    cmp -s "$anchor/.firstmate/flagship.json" "$TMP_ROOT/before" || fail 'boarding silently repaired metadata'
  done
  [ ! -e "$TMP_ROOT/forbidden" ] || fail 'gated runtime was invoked'
  pass 'the local startup gate refuses raised or foreign anchors without rewriting state'
)

options_and_unregistered_work_are_preserved() (
  local anchor="$TMP_ROOT/options" existing="$TMP_ROOT/existing"
  mkdir -p "$anchor" "$existing/.firstmate/flagship"
  configure "$anchor"
  bash "$ANCHOR_CLI" init --anchor "$anchor" --agent pi >/dev/null
  cp "$anchor/.firstmate/flagship.json" "$TMP_ROOT/options-before"
  if FM_BACKEND=zellij bash "$ANCHOR_CLI" check --anchor "$anchor" >/dev/null 2>&1; then fail 'backend changed'; fi
  if TREEHOUSE_ROOT="$FM_HOME/different" bash "$ANCHOR_CLI" check --anchor "$anchor" >/dev/null 2>&1; then fail 'recorded path changed'; fi
  if NM_HOME="$TMP_ROOT/outside" bash "$ANCHOR_CLI" check --anchor "$anchor" >/dev/null 2>&1; then fail 'selected state escaped the vessel'; fi
  cmp -s "$anchor/.firstmate/flagship.json" "$TMP_ROOT/options-before" || fail 'changed options rewrote metadata'
  printf 'keep existing work\n' > "$existing/.firstmate/flagship/work"
  configure "$existing"
  if bash "$ANCHOR_CLI" init --anchor "$existing" --agent pi >/dev/null 2>&1; then fail 'existing state was silently adopted'; fi
  [ "$(< "$existing/.firstmate/flagship/work")" = 'keep existing work' ] || fail 'existing work changed'
  pass 'backend/path mismatches and unregistered existing work refuse without conversion'
)

anchor_operations_use_one_regular_lock() (
  local anchor="$TMP_ROOT/locked" rc=0
  mkdir -p "$anchor"
  configure "$anchor"
  bash "$ANCHOR_CLI" init --anchor "$anchor" --agent pi >/dev/null
  exec 8> "$anchor/.firstmate/flagship.lock"
  flock -n 8
  if bash "$ANCHOR_CLI" init --anchor "$anchor" --agent pi >/dev/null 2>&1; then fail 'another operation bypassed the anchor lock'; fi
  if bash "$ANCHOR_CLI" sail --anchor "$anchor" >/dev/null 2>&1; then fail 'sailing bypassed the anchor lock'; fi
  exec 8>&-
  rm "$anchor/.firstmate/flagship.lock"
  mkfifo "$anchor/.firstmate/flagship.lock"
  timeout 5 bash "$ANCHOR_CLI" init --anchor "$anchor" --agent pi >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] || fail 'FIFO lock did not refuse promptly'
  rc=0
  timeout 5 bash "$ANCHOR_CLI" sail --anchor "$anchor" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] || fail 'sailing did not refuse a FIFO lock promptly'
  rm "$anchor/.firstmate/flagship.lock"
  printf 'keep\n' > "$TMP_ROOT/unrelated"
  ln -s "$TMP_ROOT/unrelated" "$anchor/.firstmate/flagship.lock"
  if bash "$ANCHOR_CLI" init --anchor "$anchor" --agent pi >/dev/null 2>&1; then fail 'symlink was treated as an anchor lock'; fi
  if bash "$ANCHOR_CLI" sail --anchor "$anchor" >/dev/null 2>&1; then fail 'sailing followed a symlink anchor lock'; fi
  [ "$(< "$TMP_ROOT/unrelated")" = keep ] || fail 'anchor lock modified an unrelated file'
  pass 'anchor operations serialize with a regular lock and reject file aliases'
)

core_environment_composes_forwarding_layers() (
  local anchor="$TMP_ROOT/environment" output forwarded nested
  env -i PATH="$PATH" HOME="$HOME" FM_ANCHOR="$TMP_ROOT/not-a-live-vessel" \
    bash -es -- "$ROOT/tests/lib.sh" <<'SH' || fail 'test helpers retained a live vessel identity'
. "$1"
test -z "${FM_ANCHOR+x}"
SH
  mkdir -p "$anchor"
  unset FM_ANCHOR FM_HOME FM_BACKEND FM_CONFIG_OVERRIDE FM_DATA_OVERRIDE FM_STATE_OVERRIDE FM_PROJECTS_OVERRIDE \
    TREEHOUSE_ROOT NM_HOME LAVISH_AXI_STATE_DIR PI_CODING_AGENT_SESSION_DIR NM_TEST_START_DAEMON FM_WORKER_ENV_FORWARD
  export FM_WORKER_ENV_FORWARD='PERSONAL_SETTING' PERSONAL_SETTING='personal value'
  export TMUX='/ambient/socket,1,0' TMUX_PANE='%1'
  if bash "$ANCHOR_CLI" init --anchor "$anchor" >/dev/null 2>&1; then fail 'initialization accepted a missing agent'; fi
  [ ! -e "$anchor/.firstmate/flagship" ] || fail 'missing agent created vessel state'
  output=$(bash "$ANCHOR_CLI" init --anchor "$anchor" --agent pi)
  [ "$(< "$anchor/.firstmate/flagship/no-mistakes/config.yaml")" = 'agent: "pi"' ] || fail 'core did not record the selected agent'
  printf 'agent: codex\n' > "$anchor/.firstmate/flagship/no-mistakes/config.yaml"
  bash "$ANCHOR_CLI" init --anchor "$anchor" --agent pi >/dev/null
  [ "$(< "$anchor/.firstmate/flagship/no-mistakes/config.yaml")" = 'agent: codex' ] || fail 'initialization rewrote existing preferences'
  jq -e --arg home "$anchor/.firstmate/flagship" '.options.FM_HOME == $home and .options.TREEHOUSE_ROOT == ($home + "/worktrees")' <<< "$output" >/dev/null || fail 'core did not supply portable defaults'
  bash "$ANCHOR_CLI" run --anchor "$anchor" -- bash -c '
    [ "$FM_ANCHOR/.firstmate/flagship" = "$FM_HOME" ] && [ "$FM_BACKEND" = tmux ] &&
    [ "$NM_HOME" = "$FM_HOME/no-mistakes" ] && [ "$NM_TEST_START_DAEMON" = 1 ] &&
    [ -z "${TMUX+x}" ] && [ -z "${TMUX_PANE+x}" ] &&
    [[ " $FM_WORKER_ENV_FORWARD " = *" TREEHOUSE_ROOT "* ]] &&
    [[ " $FM_WORKER_ENV_FORWARD " = *" PERSONAL_SETTING "* ]] && [ "$PERSONAL_SETTING" = "personal value" ]
  ' || fail 'core and caller forwarding defaults did not compose'
  forwarded=$(bash "$ANCHOR_CLI" run --anchor "$anchor" -- printenv FM_WORKER_ENV_FORWARD | tr '[:space:]' '\n' | sort -u)
  nested=$(bash "$ANCHOR_CLI" run --anchor "$anchor" -- bash "$ANCHOR_CLI" run --anchor "$anchor" -- printenv FM_WORKER_ENV_FORWARD | tr '[:space:]' '\n' | sort -u)
  [ "$nested" = "$forwarded" ] || fail 'nested execution lost forwarding names'
  for output in '' PERSONAL_SETTING; do
    FM_WORKER_ENV_FORWARD="$output" bash "$ANCHOR_CLI" run --anchor "$anchor" -- bash -c '
      [[ " $FM_WORKER_ENV_FORWARD " = *" TREEHOUSE_ROOT "* ]] &&
      { [ -z "$1" ] || [[ " $FM_WORKER_ENV_FORWARD " = *" $1 "* ]]; }
    ' bash "$output" || fail 'core did not append its names while retaining caller additions'
  done
  if FM_ANCHOR="$TMP_ROOT/other" bash "$ANCHOR_CLI" check --anchor "$anchor" >/dev/null 2>&1; then fail 'conflicting inherited anchor was accepted'; fi
  pass 'core exports portable defaults and appends forwarding names without losing caller additions'
)

raising_anchor_prompts_without_moving_or_deleting_work() (
  python3 "$ROOT/tests/fixtures/fm-raise-anchor.py" "$TMP_ROOT/raising-anchor" || fail 'raise-anchor confirmation contract failed'
  bash "$ROOT/bin/fm-raise-anchor.sh" --help | rg -q 'SIGTERM.*Y/n' || fail 'raise-anchor help omitted confirmation defaults'
  pass 'raise-anchor defaults TERM yes and KILL no, preserves records and refuses unattended/declined stops'
)

sailing_confirms_remote_process_shutdown_before_copying() (
  setup_harbors confirmed-stop
  bash "$ANCHOR_CLI" init --anchor "$FM_ANCHOR" --agent pi >/dev/null
  cat > "$FM_FIXTURE_WORLD/fakebin/no-mistakes" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >> "$NM_HOME/stop-calls"
[ "$*" = 'daemon stop --force' ] || exit 77
SH
  chmod +x "$FM_FIXTURE_WORLD/fakebin/no-mistakes"
  printf 'review history\n' > "$NM_HOME/preserved-review"
  (cd "$FM_HOME/projects"; exec python3 -c 'import pathlib,signal,time; signal.signal(signal.SIGTERM, signal.SIG_IGN); pathlib.Path("ready").touch(); time.sleep(120)') &
  local writer=$!
  trap 'kill -KILL "$writer" 2>/dev/null || true; wait "$writer" 2>/dev/null || true' EXIT
  for _ in $(seq 1 200); do [ ! -e "$FM_HOME/projects/ready" ] || break; sleep 0.02; done
  [ -e "$FM_HOME/projects/ready" ] || fail 'signal-resistant fixture did not start'
  printf 'dirty work\n' > "$FM_PROJECTS_OVERRIDE/dirty"
  activate_harbor laptop
  if printf 'n\n' | python3 "$ROOT/tests/fixtures/fm-raise-anchor.py" "$FM_FIXTURE_WORLD/declined-terminal" \
    bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --from desktop >"$FM_FIXTURE_WORLD/output" 2>"$FM_FIXTURE_WORLD/prompts"; then fail 'declined remote stop copied work'; fi
  kill -0 "$writer" || fail 'declined remote stop killed work'
  [ ! -e "$FM_FIXTURE_WORLD/copies" ] || fail 'declined remote stop started copying'
  printf 'y\n\ny\n' | python3 "$ROOT/tests/fixtures/fm-raise-anchor.py" "$FM_FIXTURE_WORLD/terminal" \
    bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --from desktop >"$FM_FIXTURE_WORLD/output" 2>"$FM_FIXTURE_WORLD/prompts" || fail 'confirmed remote stop did not sail'
  wait "$writer" 2>/dev/null || true
  trap - EXIT
  if kill -0 "$writer" 2>/dev/null; then fail 'confirmed remote writer survived'; fi
  rg -q 'Force-stop no-mistakes.*\[y/N\]' "$FM_FIXTURE_WORLD/prompts" || fail 'remote service refusal did not offer force-stop'
  [ "$(< "$NM_HOME/preserved-review")" = 'review history' ] || fail 'force-stop deleted review history'
  rg -q '^daemon stop --force$' "$NM_HOME/stop-calls" || fail 'remote force-stop did not use the supported command'
  rg -q "PID $writer" "$FM_FIXTURE_WORLD/prompts" || fail 'remote confirmation did not identify the process'
  rg -q 'SIGTERM.*\[Y/n\]' "$FM_FIXTURE_WORLD/prompts" || fail 'remote confirmation lost the TERM default'
  rg -q 'SIGKILL.*\[y/N\]' "$FM_FIXTURE_WORLD/prompts" || fail 'remote confirmation lost the KILL default'
  [ "$(< "$FM_PROJECTS_OVERRIDE/dirty")" = 'dirty work' ] || fail 'confirmed stopping discarded dirty work'
  [ -s "$FM_FIXTURE_WORLD/copies" ] || fail 'confirmed remote stop did not copy'
  pass 'sailing prompts locally and sends identity-bound approval to stop remote work before copying'
)

stale_process_approvals_never_signal_a_new_identity() (
  setup_harbors stale-stop
  bash "$ANCHOR_CLI" init --anchor "$FM_ANCHOR" --agent pi >"$FM_FIXTURE_WORLD/record"
  (cd "$FM_HOME/projects"; exec sleep 120) &
  local writer=$!
  trap 'kill "$writer" 2>/dev/null || true; wait "$writer" 2>/dev/null || true' EXIT
  bash "$ANCHOR_CLI" status --anchor "$FM_ANCHOR" | jq --argjson pid "$writer" \
    '[.processes[] | select(.pid == $pid) | .start = "stale-generation"]' >"$FM_FIXTURE_WORLD/approval"
  jq -n --slurpfile record "$FM_FIXTURE_WORLD/record" --slurpfile processes "$FM_FIXTURE_WORLD/approval" \
    '{expected:$record[0], destination:"laptop", known_harbors:["desktop","laptop"], approved:{signal:"SIGKILL", processes:$processes[0]}}' >"$FM_FIXTURE_WORLD/request"
  if bash "$ANCHOR_CLI" _peer --anchor "$FM_ANCHOR" --vessel flagship --op prepare <"$FM_FIXTURE_WORLD/request" >"$FM_FIXTURE_WORLD/output" 2>"$FM_FIXTURE_WORLD/error"; then fail 'stale process identity was accepted'; fi
  kill -0 "$writer" || fail 'stale process approval killed current work'
  rg -q 'identity changed' "$FM_FIXTURE_WORLD/error" || fail 'stale approval refusal was hidden'
  [ ! -e "$FM_FIXTURE_WORLD/copies" ] || fail 'stale approval copied work'
  pass 'source rejects stale PID/start-time approvals without signaling or copying'
)

sailing_stops_registered_work_without_discarding_state() (
  local already_stopped=${1:-no} output
  setup_harbors "known-work-$already_stopped"
  bash "$ANCHOR_CLI" init --anchor "$FM_ANCHOR" --agent pi >/dev/null
  mkdir -p "$FM_FIXTURE_WORLD/source-core/bin" "$TMUX_TMPDIR/tmux-$(id -u)"
  cp "$ROOT/bin/fm-anchor.sh" "$ROOT/bin/fm-vessel.py" "$ROOT/bin/"fm_{helm,raise_anchor,vessel_recovery}.py "$FM_FIXTURE_WORLD/source-core/bin/"
  printf '#!/bin/sh\nprintf "state: parked · fixture\\n"\n' > "$FM_FIXTURE_WORLD/source-core/bin/fm-crew-state.sh"
  chmod +x "$FM_FIXTURE_WORLD/source-core/bin/fm-crew-state.sh"
  for entry in 'fm-control.sh control' 'fm-watch-arm.sh watch'; do
    read -r name operation <<< "$entry"
    printf '#!/bin/sh\nexec python3 "%s/tests/fixtures/fm-vessel-harbors.py" %s "$@"\n' "$ROOT" "$operation" > "$FM_FIXTURE_WORLD/source-core/bin/$name"
    chmod +x "$FM_FIXTURE_WORLD/source-core/bin/$name"
  done
  rm "$FM_FIXTURE_WORLD/hosts/desktop/home/.local/share/firstmate"
  ln -s "$FM_FIXTURE_WORLD/source-core" "$FM_FIXTURE_WORLD/hosts/desktop/home/.local/share/firstmate"
  for entry in 'tmux tmux' 'no-mistakes daemon'; do
    read -r name operation <<< "$entry"
    printf '#!/bin/sh\nexec python3 "%s/tests/fixtures/fm-vessel-harbors.py" %s "$@"\n' "$ROOT" "$operation" > "$FM_FIXTURE_WORLD/fakebin/$name"
    chmod +x "$FM_FIXTURE_WORLD/fakebin/$name"
  done
  sleep 120 &
  local worker=$! server
  printf '%s\n' "$worker" > "$FM_FIXTURE_WORLD/worker.pid"
  python3 -c 'import os, socket, time; s = socket.socket(socket.AF_UNIX); s.bind(os.environ["TMUX_TMPDIR"] + "/tmux-" + str(os.getuid()) + "/default"); time.sleep(120)' &
  server=$!
  printf '%s\n' "$server" > "$FM_FIXTURE_WORLD/tmux.pid"
  trap 'kill "$worker" "$server" 2>/dev/null || true; wait "$worker" "$server" 2>/dev/null || true' EXIT
  for _ in $(seq 1 100); do [ ! -S "$TMUX_TMPDIR/tmux-$(id -u)/default" ] || break; sleep 0.02; done
  [ -S "$TMUX_TMPDIR/tmux-$(id -u)/default" ] || fail 'private socket fixture did not start'
  local task=fixture-worker project="$FM_PROJECTS_OVERRIDE/project"
  fm_git_init_commit "$project"
  git -C "$project" worktree add --quiet -b "$task" "$TREEHOUSE_ROOT/$task"
  mkdir -p "$FM_DATA_OVERRIDE/$task"
  printf 'original instructions\n' > "$FM_DATA_OVERRIDE/$task/brief.md"
  printf 'kind=ship\nwindow=firstmate:fm-%s\nworktree=%s\nproject=%s\nharness=pi\nmode=local-only\nbranch=%s\n' \
    "$task" "$TREEHOUSE_ROOT/$task" "$project" "$task" > "$FM_STATE_OVERRIDE/$task.meta"
  printf 'uncommitted work\n' > "$TREEHOUSE_ROOT/$task/file"
  # The destination rechecks current waiting ownership with the real classifier.
  printf 'pr=https://example.invalid/pull/7\nhead=abc\nparked_at=1\n' > "$FM_STATE_OVERRIDE/$task.review-park"
  touch "$NM_HOME/fixture-daemon-running"
  if [ "$already_stopped" = yes ]; then
    bash "$FM_FIXTURE_WORLD/source-core/bin/fm-anchor.sh" allstop --anchor "$FM_ANCHOR" >/dev/null || fail 'source allstop failed'
    [ ! -S "$TMUX_TMPDIR/tmux-$(id -u)/default" ] || fail 'source allstop left the old server'
    cp "$FM_STATE_OVERRIDE/$task.meta" "$FM_FIXTURE_WORLD/original-meta"
    rg -v '^branch=' "$FM_FIXTURE_WORLD/original-meta" > "$FM_STATE_OVERRIDE/$task.meta"
    printf 'branch=unverified\n' >> "$FM_STATE_OVERRIDE/$task.meta"
    activate_harbor laptop
    if output=$(bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --from desktop 2>&1); then fail 'copied a worker that no longer matched its verified stop'; fi
    assert_contains "$output" 'task identity or isolated directory changed since allstop' "source must check the stopped worker before copying: $output"
    [ ! -e "$FM_FIXTURE_WORLD/copies" ] || fail 'sailing copied an unverified worker'
    jq -e '.anchored' "$FM_FIXTURE_WORLD/hosts/desktop/anchor/.firstmate/flagship.json" >/dev/null || fail 'rejected checkpoint made the source inactive'
    activate_harbor desktop
    cp "$FM_FIXTURE_WORLD/original-meta" "$FM_STATE_OVERRIDE/$task.meta"
  fi
  activate_harbor laptop
  touch "$FM_FIXTURE_WORLD/fail-copy"
  if bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --from desktop >/dev/null 2>&1; then
    fail 'failed copy activated a destination with registered work'
  fi
  rm "$FM_FIXTURE_WORLD/fail-copy"
  bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --from desktop >/dev/null || fail 'sail retry lost the verified worker stop'
  wait "$worker" 2>/dev/null || true
  wait "$server" 2>/dev/null || true
  trap - EXIT
  jq -se 'any(.operation == "control" and .args == ["fixture-worker", "exit"]) and any(.operation == "watch" and .args == ["--stop"]) and any(.operation == "daemon" and .args == ["daemon", "stop"]) and any(.operation == "tmux" and .args[2] == "kill-server")' "$FM_FIXTURE_WORLD/stop-calls" >/dev/null || fail 'stop did not use the existing scoped tool interfaces'
  [ "$(< "$TREEHOUSE_ROOT/$task/file")" = 'uncommitted work' ] && [ -f "$FM_STATE_OVERRIDE/$task.meta" ] || fail 'stopping discarded work or task records'
  bash "$ANCHOR_CLI" allstop --anchor "$FM_ANCHOR" >/dev/null || fail 'destination did not recognize the stopped worker'
  bash "$ANCHOR_CLI" aheadfull --anchor "$FM_ANCHOR" || fail 'destination did not accept the transferred recovery receipt'
  [ ! -S "$TMUX_TMPDIR/tmux-$(id -u)/default" ] || fail 'resume launched deliberately parked work'
  jq -se '[.[] | select(.operation == "control")] | length == 1' "$FM_FIXTURE_WORLD/stop-calls" >/dev/null || fail 'retry stopped the worker more than once'
  if [ "$already_stopped" = yes ]; then
    pass 'sailing reuses a verified allstop without restarting the worker and refuses changed task identity before copying'
  else
    pass 'sailing stops registered workers and leaves the transferred task recoverable'
  fi
)

sailing_reuses_verified_allstop() {
  sailing_stops_registered_work_without_discarding_state yes
}

pushing_reuses_empty_allstop() (
  setup_harbors push-allstop
  bash "$ANCHOR_CLI" init --anchor "$FM_ANCHOR" --agent pi >/dev/null
  printf 'preserve\n' > "$FM_HOME/projects/work"
  bash "$ANCHOR_CLI" allstop --anchor "$FM_ANCHOR" >/dev/null || fail 'source empty allstop failed'
  bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --to laptop >/dev/null || fail 'push refused a stopped vessel with no workers'
  activate_harbor laptop
  bash "$ANCHOR_CLI" open --anchor "$FM_ANCHOR" --agent pi -- \
    bash "$ANCHOR_CLI" aheadfull --anchor "$FM_ANCHOR" --if-pending -- touch "$FM_FIXTURE_WORLD/opened" >/dev/null \
    || fail 'arriving vessel could not open after push'
  [ -e "$FM_FIXTURE_WORLD/opened" ] && [ "$(< "$FM_HOME/projects/work")" = preserve ] || fail 'push lost the vessel payload or stranded start'
  pass 'pushing an already stopped vessel with no workers rebinds its empty shutdown record and opens at the destination'
)

unavailable_sources_report_the_payload_reason() (
  setup_harbors unavailable-source
  bash "$ANCHOR_CLI" init --anchor "$FM_ANCHOR" --agent pi >/dev/null
  printf 'changed\n' > "$FM_CONFIG_OVERRIDE/backend"
  activate_harbor laptop
  if bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --from desktop >"$FM_FIXTURE_WORLD/error" 2>&1; then fail 'an unavailable payload was copied'; fi
  rg -q 'vessel backend configuration changed' "$FM_FIXTURE_WORLD/error" || fail 'payload refusal reason was hidden'
  jq -e '.anchored' "$FM_FIXTURE_WORLD/hosts/desktop/anchor/.firstmate/flagship.json" >/dev/null || fail 'payload refusal changed source ownership'
  pass 'discovery explains an unavailable payload instead of hiding the peer validation error'
)

source_stop_errors_preserve_the_refusal_reason() (
  setup_harbors stop-refusal
  bash "$ANCHOR_CLI" init --anchor "$FM_ANCHOR" --agent pi >/dev/null
  printf '#!/bin/sh\nprintf "active validation must stop first\\n" >&2\nexit 77\n' > "$FM_FIXTURE_WORLD/fakebin/no-mistakes"
  chmod +x "$FM_FIXTURE_WORLD/fakebin/no-mistakes"
  activate_harbor laptop
  if bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --from desktop >"$FM_FIXTURE_WORLD/error" 2>&1; then fail 'refused daemon stop copied data'; fi
  rg -q 'active validation must stop first' "$FM_FIXTURE_WORLD/error" || fail 'daemon refusal stderr was hidden'
  rg -q 'exit 77' "$FM_FIXTURE_WORLD/error" || fail 'daemon refusal exit code was hidden'
  [ ! -e "$FM_ANCHOR/.firstmate/flagship.json" ] || fail 'refused daemon stop activated a destination'
  pass 'a refused service stop blocks copying and retains its actual diagnostic and exit code'
)

unknown_source_work_blocks_copy_without_killing_it() (
  setup_harbors unknown-work
  bash "$ANCHOR_CLI" init --anchor "$FM_ANCHOR" --agent pi >/dev/null
  (cd "$FM_HOME/projects"; exec sleep 120) &
  local writer=$!
  trap 'kill "$writer" 2>/dev/null || true; wait "$writer" 2>/dev/null || true' EXIT
  bash "$ANCHOR_CLI" status --anchor "$FM_ANCHOR" | jq -e --argjson pid "$writer" '.processes | any(.pid == $pid)' >/dev/null || fail 'status missed source work'
  activate_harbor laptop
  if bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --from desktop >"$FM_FIXTURE_WORLD/error" 2>&1; then fail 'live unknown source work was copied'; fi
  kill -0 "$writer" || fail 'sailing killed an unknown process'
  rg -q 'source work has not stopped' "$FM_FIXTURE_WORLD/error" || fail 'remaining source work was hidden'
  rg -q "\"pid\": $writer" "$FM_FIXTURE_WORLD/error" || fail 'remaining source process was not identified'
  [ ! -e "$FM_ANCHOR/.firstmate/flagship.json" ] || fail 'failed source stop activated a destination'
  jq -e '.anchored == false and .sailing_to == "laptop"' "$FM_FIXTURE_WORLD/hosts/desktop/anchor/.firstmate/flagship.json" >/dev/null || fail 'stop did not reserve and fence the source'
  kill "$writer"
  wait "$writer" 2>/dev/null || true
  trap - EXIT
  bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --from desktop >/dev/null || fail 'stopped source could not retry sailing'
  pass 'unknown source processes block copying without being killed and the reserved transfer can retry'
)

vessel_projects_clone_origins_only_when_missing() (
  local anchor="$TMP_ROOT/discovered projects" origin="$TMP_ROOT/project-origin" project object expected
  mkdir -p "$anchor/team" "$anchor/other"
  git init -qb main "$origin"
  printf 'from origin\n' > "$origin/file"
  git -C "$origin" add file
  git -c core.hooksPath=/dev/null -c user.name=Fixture -c user.email=fixture@example.invalid -C "$origin" commit -qm initial
  git clone -q "$origin" "$anchor/team/repo"
  git clone -q "$origin" "$anchor/other/repo"
  git clone -q --separate-git-dir "$TMP_ROOT/separate-git" "$origin" "$anchor/separate"
  git clone -q "$origin" "$anchor/team/repo/nested"
  git -c core.hooksPath=/dev/null -C "$anchor/team/repo" worktree add -q --detach "$anchor/.treehouse/.treehouse/repo/1/repo" main
  git -c core.hooksPath=/dev/null -C "$anchor/team/repo" worktree add -q --detach "$anchor/linked-project" main
  ln -s "$anchor/other" "$anchor/linked"
  mkdir -p "$anchor/.scratch/stale-repo"
  printf 'gitdir: %s\n' "$TMP_ROOT/missing-gitdir" > "$anchor/.scratch/stale-repo/.git"
  git clone -q "$origin" "$anchor/team/.cache/repo"
  git -C "$anchor/team/repo" branch other
  mv "$anchor/team/repo/.git/objects" "$TMP_ROOT/borrowed-objects"
  mkdir -p "$anchor/team/repo/.git/objects/info"
  printf '%s\n' "$TMP_ROOT/borrowed-objects" > "$anchor/team/repo/.git/objects/info/alternates"
  printf 'from local main\n' > "$anchor/team/repo/file"
  git -C "$anchor/team/repo" add file
  git -c core.hooksPath=/dev/null -c user.name=Fixture -c user.email=fixture@example.invalid -C "$anchor/team/repo" commit -qm local-main
  git -c core.hooksPath=/dev/null -C "$anchor/team/repo" checkout -q other
  printf 'host-only changes\n' > "$anchor/team/repo/file"
  configure "$anchor"
  bash "$ANCHOR_CLI" init --anchor "$anchor" --agent pi >/dev/null
  [ ! -e "$FM_PROJECTS_OVERRIDE/.treehouse" ] && [ ! -e "$FM_PROJECTS_OVERRIDE/linked-project" ] || fail 'discovery cloned linked worktrees as additional projects'
  [ ! -e "$FM_PROJECTS_OVERRIDE/.scratch" ] && [ ! -e "$FM_PROJECTS_OVERRIDE/team/.cache" ] || fail 'discovery entered hidden directories'
  for project in team/repo other/repo separate; do
    expected='from origin'
    [ "$project" != team/repo ] || expected='from local main'
    [ "$(< "$FM_PROJECTS_OVERRIDE/$project/file")" = "$expected" ] || fail 'vessel project did not clone local main'
    [ "$(git -C "$FM_PROJECTS_OVERRIDE/$project" remote get-url local)" = "$anchor/$project" ] || fail 'local remote does not point at the discovered source'
    [ "$(git -C "$FM_PROJECTS_OVERRIDE/$project" remote get-url origin)" = "$origin" ] || fail 'original origin URL was not preserved'
    [ "$(git -C "$FM_PROJECTS_OVERRIDE/$project" config branch.main.remote)" = origin ] || fail 'main tracks the local source rather than origin'
    [ "$(git -C "$FM_PROJECTS_OVERRIDE/$project" config remote.origin.fetch)" = '+refs/heads/main:refs/remotes/origin/main' ] || fail 'origin fetch is not limited to main'
    if git -C "$FM_PROJECTS_OVERRIDE/$project" show-ref --verify --quiet refs/remotes/local/other; then fail 'single-branch clone copied another branch'; fi
    [ "$(git -C "$FM_PROJECTS_OVERRIDE/$project" rev-parse --path-format=absolute --git-common-dir)" = "$FM_PROJECTS_OVERRIDE/$project/.git" ] || fail 'vessel clone borrowed external Git storage'
    [ ! -e "$FM_PROJECTS_OVERRIDE/$project/.git/objects/info/alternates" ] || fail 'vessel clone borrowed external objects'
  done
  object=$(git -C "$anchor/other/repo" rev-parse 'main^{tree}')
  [ "$(stat -c %i "$anchor/other/repo/.git/objects/${object:0:2}/${object:2}")" = "$(stat -c %i "$FM_PROJECTS_OVERRIDE/other/repo/.git/objects/${object:0:2}/${object:2}")" ] || fail 'ordinary local clone did not reuse immutable objects'
  [ ! -e "$FM_PROJECTS_OVERRIDE/team/repo/nested" ] && [ ! -e "$FM_PROJECTS_OVERRIDE/linked" ] || fail 'discovery entered a repository or followed a directory symlink'
  printf 'travelling changes\n' > "$FM_PROJECTS_OVERRIDE/team/repo/file"
  git -C "$anchor/team/repo" remote remove origin
  bash "$ANCHOR_CLI" init --anchor "$anchor" --agent pi >/dev/null
  [ "$(< "$FM_PROJECTS_OVERRIDE/team/repo/file")" = 'travelling changes' ] || fail 'initialization overwrote an existing vessel clone'
  git clone -q "$origin" "$anchor/new-repo"
  bash "$ANCHOR_CLI" run --anchor "$anchor" -- test -d "$FM_PROJECTS_OVERRIDE/new-repo/.git" || fail 'launch did not provision a newly discovered repo'
  git -c core.hooksPath=/dev/null -C "$FM_PROJECTS_OVERRIDE/team/repo" worktree add -qb worker "$TREEHOUSE_ROOT/worker"
  rm -rf "$origin" "$anchor/team" "$anchor/other" "$anchor/new-repo" "$anchor/separate" "$TMP_ROOT/separate-git" "$TMP_ROOT/borrowed-objects"
  [ "$(git -C "$TREEHOUSE_ROOT/worker" show HEAD:file)" = 'from local main' ] || fail 'worker still depended on outside Git storage'
  pass 'missing projects clone only local main with hardlinks where possible, separate remotes and no borrowed Git storage'
)

vessel_project_failures_block_launch_and_can_retry() (
  local anchor="$TMP_ROOT/missing origin" origin="$TMP_ROOT/retry-origin" fakebin="$TMP_ROOT/clone-failure-bin"
  mkdir -p "$anchor"
  git init -qb main "$anchor/repo"
  configure "$anchor"
  bash "$ANCHOR_CLI" init --anchor "$anchor" --agent pi >"$TMP_ROOT/no-origin" 2>&1 || fail 'a missing origin stopped initialization'
  rg -q 'skipping repo: no origin' "$TMP_ROOT/no-origin" || fail 'missing origin skip was not explained'
  [ ! -e "$FM_PROJECTS_OVERRIDE/repo" ] || fail 'an originless repository was cloned'
  bash "$ANCHOR_CLI" run --anchor "$anchor" -- touch "$TMP_ROOT/missing-origin-launched" >"$TMP_ROOT/no-origin-run" 2>&1 || fail 'a missing origin stopped launch'
  rg -q 'skipping repo: no origin' "$TMP_ROOT/no-origin-run" || fail 'launch did not explain the skipped repository'
  [ -f "$TMP_ROOT/missing-origin-launched" ] || fail 'originless repository prevented the launch command'
  git init -qb main "$anchor/empty-url"
  git -C "$anchor/empty-url" config remote.origin.url ''
  bash "$ANCHOR_CLI" init --anchor "$anchor" --agent pi >"$TMP_ROOT/empty-origin" 2>&1 || fail 'an empty origin URL stopped initialization'
  rg -q 'skipping empty-url: no origin' "$TMP_ROOT/empty-origin" || fail 'empty origin URL skip was not explained'
  [ ! -e "$FM_PROJECTS_OVERRIDE/empty-url" ] || fail 'a repository with an empty origin URL was cloned'
  git -C "$anchor/repo" config "url.$origin.insteadOf" 'fixture-origin:'
  git -C "$anchor/repo" remote add origin 'fixture-origin:'
  bash "$ANCHOR_CLI" init --anchor "$anchor" --agent pi >"$TMP_ROOT/no-branch" 2>&1 || fail 'an unborn branch blocked initialization'
  rg -q 'no local main or master branch' "$TMP_ROOT/no-branch" || fail 'unborn branch skip was not explained'
  [ ! -e "$FM_PROJECTS_OVERRIDE/repo" ] || fail 'an unborn branch was cloned'
  printf 'available locally\n' > "$anchor/repo/file"
  git -C "$anchor/repo" add file
  git -c core.hooksPath=/dev/null -c user.name=Fixture -c user.email=fixture@example.invalid -C "$anchor/repo" commit -qm main
  mkdir -p "$fakebin"
  export FM_TEST_REAL_GIT
  FM_TEST_REAL_GIT=$(command -v git)
  # shellcheck disable=SC2016
  printf '#!/bin/sh\n[ "$1" != clone ] || exit 77\nexec "$FM_TEST_REAL_GIT" "$@"\n' > "$fakebin/git"
  chmod +x "$fakebin/git"
  if PATH="$fakebin:$PATH" bash "$ANCHOR_CLI" init --anchor "$anchor" --agent pi >/dev/null 2>&1; then fail 'failed clone was ignored'; fi
  if PATH="$fakebin:$PATH" bash "$ANCHOR_CLI" run --anchor "$anchor" -- touch "$TMP_ROOT/failed-clone-launched" >/dev/null 2>&1; then fail 'failed clone permitted launch'; fi
  [ ! -e "$TMP_ROOT/failed-clone-launched" ] || fail 'failed clone executed the launch command'
  bash "$ANCHOR_CLI" init --anchor "$anchor" --agent pi >/dev/null
  [ -d "$FM_PROJECTS_OVERRIDE/repo/.git" ] || fail 'failed provisioning could not be retried'
  [ "$(git -C "$FM_PROJECTS_OVERRIDE/repo" remote get-url origin)" = "$origin" ] || fail 'source origin URL rewriting was lost'
  [ ! -e "$origin" ] || fail 'fixture unexpectedly made origin available'
  git init -qb main "$anchor/broken"
  printf '[broken\n' >> "$anchor/broken/.git/config"
  if bash "$ANCHOR_CLI" run --anchor "$anchor" -- touch "$TMP_ROOT/broken-config-launched" >"$TMP_ROOT/broken-origin" 2>&1; then fail 'a broken Git configuration was treated as a missing origin'; fi
  rg -q 'cannot read origin' "$TMP_ROOT/broken-origin" || fail 'broken Git configuration diagnostics were hidden'
  [ ! -e "$TMP_ROOT/broken-config-launched" ] || fail 'broken Git configuration permitted launch'
  pass 'missing origins and branches warn and skip; clone and configuration failures block launch and can retry'
)

pushing_anchors_the_destination_without_reverse_ssh() (
  setup_harbors push-offline
  bash "$ANCHOR_CLI" init --anchor "$FM_ANCHOR" --agent pi >/dev/null
  printf 'portable work\n' > "$FM_PROJECTS_OVERRIDE/work"
  git init -q "$FM_PROJECTS_OVERRIDE/repo"
  printf 'tracked\n' > "$FM_PROJECTS_OVERRIDE/repo/file"
  git -C "$FM_PROJECTS_OVERRIDE/repo" add file
  git -c core.hooksPath=/dev/null -c user.name=Fixture -c user.email=fixture@example.invalid -C "$FM_PROJECTS_OVERRIDE/repo" commit -qm initial
  git -c core.hooksPath=/dev/null -C "$FM_PROJECTS_OVERRIDE/repo" worktree add -qb push-worker "$TREEHOUSE_ROOT/push-worker"
  printf 'uncommitted\n' > "$TREEHOUSE_ROOT/push-worker/file"
  mkdir -p "$FM_HOME/pi/primary"
  printf 'history\n' > "$FM_HOME/pi/primary/session.jsonl"
  printf 'old runtime lock\n' > "$FM_STATE_OVERRIDE/.lock"
  touch "$FM_FIXTURE_WORLD/desktop.no-inbound"
  bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --to LAPTOP >/dev/null
  jq -e '.anchored == false and .last_known_harbor == "laptop" and (has("sailing_to") | not)' "$FM_ANCHOR/.firstmate/flagship.json" >/dev/null || fail 'push left the source anchored or uncommitted'
  jq -se 'all(.from == "desktop" and .to == "laptop")' "$FM_FIXTURE_WORLD/ssh-operations" >/dev/null || fail 'push attempted reverse SSH'
  activate_harbor laptop
  [ "$(< "$FM_PROJECTS_OVERRIDE/work")" = 'portable work' ] && [ "$(< "$FM_HOME/pi/primary/session.jsonl")" = history ] || fail 'push lost working data or history'
  [ ! -e "$FM_STATE_OVERRIDE/.lock" ] || fail 'push copied the source session lock'
  [ "$(git -C "$TREEHOUSE_ROOT/push-worker" status --porcelain)" = ' M file' ] && [ "$(< "$TREEHOUSE_ROOT/push-worker/file")" = uncommitted ] || fail 'push lost linked Git storage or uncommitted work'
  bash "$ANCHOR_CLI" check --anchor "$FM_ANCHOR" >/dev/null || fail 'pushed destination cannot launch with source offline'
  bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" >/dev/null || fail 'local launch tried to contact the offline source'
  printf 'delete me\n' > "$FM_PROJECTS_OVERRIDE/obsolete"
  bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --to third >/dev/null
  activate_harbor third
  rm "$FM_PROJECTS_OVERRIDE/obsolete"
  printf 'updated work\n' > "$FM_PROJECTS_OVERRIDE/work"
  bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --to laptop >/dev/null
  activate_harbor laptop
  [ ! -e "$FM_PROJECTS_OVERRIDE/obsolete" ] && [ "$(< "$FM_PROJECTS_OVERRIDE/work")" = 'updated work' ] || fail 'push did not mirror into an inactive cache'
  pass 'outbound-only pushing anchors the destination before the source goes offline and mirrors returning caches'
)

pushing_retries_copy_and_activation_failures() (
  setup_harbors push-retries
  bash "$ANCHOR_CLI" init --anchor "$FM_ANCHOR" --agent pi >/dev/null
  printf 'keep\n' > "$FM_PROJECTS_OVERRIDE/work"
  touch "$FM_FIXTURE_WORLD/laptop.fail-receive-after"
  if bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --to laptop >/dev/null 2>&1; then fail 'lost receive acknowledgement was ignored'; fi
  jq -e '.anchored' "$FM_ANCHOR/.firstmate/flagship.json" >/dev/null || fail 'source stopped before receiver acknowledgement'
  rm "$FM_FIXTURE_WORLD/laptop.fail-receive-after"
  touch "$FM_FIXTURE_WORLD/fail-copy"
  if bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --to laptop >/dev/null 2>&1; then fail 'failed outbound copy activated a destination'; fi
  jq -e '.anchored == false and .sailing_to == "laptop"' "$FM_ANCHOR/.firstmate/flagship.json" >/dev/null || fail 'failed push did not retain its source reservation'
  rm "$FM_FIXTURE_WORLD/fail-copy"
  touch "$FM_FIXTURE_WORLD/laptop.fail-activate"
  if bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --to laptop >/dev/null 2>&1; then fail 'failed receiver activation was ignored'; fi
  jq -e '.anchored == false and .last_known_harbor == "laptop" and (has("sailing_to") | not)' "$FM_ANCHOR/.firstmate/flagship.json" >/dev/null || fail 'source did not commit before activating its destination'
  jq -e '.anchored == false and .sailing_to == "laptop"' "$FM_FIXTURE_WORLD/hosts/laptop/anchor/.firstmate/flagship.json" >/dev/null || fail 'failed activation enabled the receiver'
  rm "$FM_FIXTURE_WORLD/laptop.fail-activate"
  bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --to laptop >/dev/null || fail 'pending pushed arrival could not retry'
  pass 'receive acknowledgement, copy and activation failures keep work intact and permit retry to the same destination'
)

pushing_lost_activation_ack_never_overwrites_active_work() (
  setup_harbors push-lost-ack
  bash "$ANCHOR_CLI" init --anchor "$FM_ANCHOR" --agent pi >/dev/null
  printf 'original\n' > "$FM_PROJECTS_OVERRIDE/work"
  touch "$FM_FIXTURE_WORLD/laptop.fail-activate-after"
  if bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --to laptop >/dev/null 2>&1; then fail 'lost activation acknowledgement was reported as received'; fi
  activate_harbor laptop
  bash "$ANCHOR_CLI" check --anchor "$FM_ANCHOR" >/dev/null || fail 'ack-loss fixture did not activate the receiver'
  printf 'new destination work\n' > "$FM_PROJECTS_OVERRIDE/work"
  activate_harbor desktop
  rm "$FM_FIXTURE_WORLD/laptop.fail-activate-after"
  local before
  before=$(wc -l < "$FM_FIXTURE_WORLD/copies")
  bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --to laptop >/dev/null || fail 'completed push was not recognized on retry'
  [ "$(wc -l < "$FM_FIXTURE_WORLD/copies")" = "$before" ] || fail 'retry overwrote the active destination with stale source cache'
  [ "$(< "$FM_FIXTURE_WORLD/hosts/laptop/anchor/.firstmate/flagship/projects/work")" = 'new destination work' ] || fail 'ack retry lost authoritative work'
  if bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --to third >/dev/null 2>&1; then fail 'inactive cache was exported to an unrelated destination'; fi
  pass 'lost push acknowledgement is recovered without recopying over active work or exporting inactive caches elsewhere'
)

pushing_rejects_conflicts_and_its_own_primary() (
  setup_harbors push-refusals
  bash "$ANCHOR_CLI" init --anchor "$FM_ANCHOR" --agent pi >/dev/null
  activate_harbor laptop
  bash "$ANCHOR_CLI" init --anchor "$FM_ANCHOR" --agent pi >/dev/null
  activate_harbor desktop
  if bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --to laptop >/dev/null 2>&1; then fail 'push replaced a foreign anchored vessel'; fi
  jq -e '.anchored' "$FM_ANCHOR/.firstmate/flagship.json" >/dev/null || fail 'conflicting destination stopped the source'
  jq '.anchored = false' "$FM_FIXTURE_WORLD/hosts/laptop/anchor/.firstmate/flagship.json" > "$FM_FIXTURE_WORLD/cache"
  mv "$FM_FIXTURE_WORLD/cache" "$FM_FIXTURE_WORLD/hosts/laptop/anchor/.firstmate/flagship.json"
  if bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --to laptop >/dev/null 2>&1; then fail 'push adopted a foreign inactive cache'; fi
  mkdir -p "$FM_FIXTURE_WORLD/hosts/third/anchor/.firstmate/flagship"
  printf 'keep\n' > "$FM_FIXTURE_WORLD/hosts/third/anchor/.firstmate/flagship/unregistered"
  if bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --to third >/dev/null 2>&1; then fail 'push overwrote unregistered destination data'; fi
  [ "$(< "$FM_FIXTURE_WORLD/hosts/third/anchor/.firstmate/flagship/unregistered")" = keep ] || fail 'receiver refusal changed unregistered data'
  jq -e '.anchored' "$FM_ANCHOR/.firstmate/flagship.json" >/dev/null || fail 'receiver preflight stopped the source'
  if bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --to desktop >/dev/null 2>&1; then fail 'push sailed to its own harbor'; fi
  if bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --from laptop --to third >/dev/null 2>&1; then fail 'ambiguous sailing direction was accepted'; fi
  printf '%s\n' "$$" > "$FM_STATE_OVERRIDE/.lock"
  if bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --to third >"$FM_FIXTURE_WORLD/error" 2>&1; then fail 'push could shut down its calling primary'; fi
  rg -q 'separate terminal' "$FM_FIXTURE_WORLD/error" || fail 'source-primary restriction was not explained'
  [ ! -e "$FM_FIXTURE_WORLD/copies" ] || fail 'refused push copied data'
  pass 'push refuses occupied destinations, ambiguous flags and execution inside its source primary before copying'
)

pushing_unknown_work_refuses_without_killing_it() (
  setup_harbors push-unknown
  bash "$ANCHOR_CLI" init --anchor "$FM_ANCHOR" --agent pi >/dev/null
  (cd "$FM_PROJECTS_OVERRIDE"; exec sleep 120) &
  local writer=$!
  trap 'kill "$writer" 2>/dev/null || true; wait "$writer" 2>/dev/null || true' EXIT
  if bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --to laptop >"$FM_FIXTURE_WORLD/error" 2>&1; then fail 'push copied unknown live source work'; fi
  kill -0 "$writer" || fail 'push killed an unfamiliar process'
  [ ! -e "$FM_FIXTURE_WORLD/copies" ] || fail 'push copied before stopping source work'
  jq -e '.anchored == false' "$FM_FIXTURE_WORLD/hosts/laptop/anchor/.firstmate/flagship.json" >/dev/null || fail 'push launched a receiver before cleanup'
  kill "$writer"
  wait "$writer" 2>/dev/null || true
  trap - EXIT
  bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --to laptop >/dev/null || fail 'push could not resume after cleanup'
  pass 'push uses the existing source-stop refusal and resumes without killing unknown work'
)

scuttling_waits_for_requested_primary_cleanup() (
  local anchor="$TMP_ROOT/scuttle-coordination" fakebin="$TMP_ROOT/scuttle-pi-bin" primary writer coordinator
  mkdir -p "$anchor" "$fakebin"
  configure "$anchor"
  bash "$ANCHOR_CLI" init --anchor "$anchor" --agent pi >/dev/null
  ln -s "$(command -v sleep)" "$fakebin/pi"
  "$fakebin/pi" 120 &
  primary=$!
  printf '%s\n' "$primary" > "$FM_STATE_OVERRIDE/.lock"
  (cd "$FM_PROJECTS_OVERRIDE"; exec sleep 120) &
  writer=$!
  env -i PATH=/usr/bin:/bin HOME="$HOME" python3 - "$FM_STATE_OVERRIDE/inbox" "$writer" <<'PY' &
import pathlib, signal, os, sys, time
inbox = pathlib.Path(sys.argv[1])
for _ in range(200):
    if list(inbox.glob('*.note')):
        time.sleep(0.25)
        os.kill(int(sys.argv[2]), signal.SIGTERM)
        break
    time.sleep(0.025)
else:
    raise SystemExit('source primary never received its cleanup request')
PY
  coordinator=$!
  trap 'kill "$primary" "$writer" "$coordinator" 2>/dev/null || true; wait "$primary" "$writer" "$coordinator" 2>/dev/null || true' EXIT
  if ! PATH="$fakebin:$PATH" bash "$ANCHOR_CLI" scuttle --anchor "$anchor" --confirm >"$TMP_ROOT/scuttle-coordination-error" 2>&1; then
    wait "$coordinator" 2>/dev/null || true
    fail "scuttle aborted instead of waiting for requested cleanup: $(< "$TMP_ROOT/scuttle-coordination-error")"
  fi
  wait "$primary" "$writer" 2>/dev/null || true
  wait "$coordinator" || fail 'simulated primary cleanup did not finish'
  trap - EXIT
  [ ! -e "$FM_HOME" ] && [ ! -e "$anchor/.firstmate/flagship.json" ] || fail 'coordinated scuttle did not delete the vessel'
  pass 'scuttle waits for requested primary cleanup, stops the primary and finishes without a second confirmation'
)

scuttling_requires_confirmation_and_preserves_outside_files() (
  local anchor="$TMP_ROOT/scuttle" outside="$TMP_ROOT/scuttle-outside"
  mkdir -p "$anchor" "$outside"
  configure "$anchor"
  bash "$ANCHOR_CLI" init --anchor "$anchor" --agent pi >/dev/null
  printf 'keep\n' > "$outside/shared"
  chmod 444 "$outside/shared"
  chmod 500 "$outside"
  mkdir -p "$FM_STATE_OVERRIDE/task.git-hooks" "$FM_HOME/cache"
  printf 'hook\n' > "$FM_STATE_OVERRIDE/task.git-hooks/pre-commit"
  chmod 500 "$FM_STATE_OVERRIDE/task.git-hooks" "$FM_STATE_OVERRIDE/task.git-hooks/pre-commit"
  ln "$outside/shared" "$FM_HOME/cache/hardlinked"
  ln -s "$outside" "$FM_HOME/cache/outside-link"
  printf 'anchor sibling\n' > "$anchor/keep"
  if bash "$ANCHOR_CLI" scuttle --anchor "$anchor" >/dev/null 2>&1; then fail 'scuttle accepted missing confirmation'; fi
  [ -f "$FM_HOME/cache/hardlinked" ] && [ -f "$anchor/.firstmate/flagship.json" ] || fail 'unconfirmed scuttle deleted data'
  bash "$ANCHOR_CLI" scuttle --anchor "$anchor" --confirm >/dev/null || fail 'confirmed scuttle could not remove read-only hook directories'
  [ ! -e "$FM_HOME" ] && [ ! -e "$anchor/.firstmate/flagship.json" ] && [ ! -e "$anchor/.firstmate/flagship.lock" ] || fail 'scuttle left vessel or metadata behind'
  bash "$ANCHOR_CLI" scuttle --anchor "$anchor" --confirm >/dev/null || fail 'scuttle could not handle an already empty anchor'
  [ ! -e "$FM_HOME" ] && [ ! -e "$anchor/.firstmate/flagship.lock" ] || fail 'empty scuttle recreated lasting state'
  [ "$(< "$outside/shared")" = keep ] && [ "$(stat -c %a "$outside/shared")" = 444 ] && [ "$(stat -c %a "$outside")" = 500 ] || fail 'scuttle followed an outside link or changed shared-file permissions'
  [ "$(< "$anchor/keep")" = 'anchor sibling' ] || fail 'scuttle deleted unrelated anchor contents'
  chmod 700 "$outside"
  pass 'confirmed scuttle removes read-only vessel directories and metadata without chmodding hardlinked files or following symlinks'
)

scuttling_refuses_live_work_and_its_own_primary() (
  local anchor="$TMP_ROOT/scuttle-refusal" writer
  mkdir -p "$anchor"
  configure "$anchor"
  bash "$ANCHOR_CLI" init --anchor "$anchor" --agent pi >/dev/null
  printf 'uncommitted\n' > "$FM_PROJECTS_OVERRIDE/work"
  printf '%s\n' "$$" > "$FM_STATE_OVERRIDE/.lock"
  if bash "$ANCHOR_CLI" scuttle --anchor "$anchor" --confirm >"$TMP_ROOT/scuttle-primary-error" 2>&1; then fail 'scuttle could stop its own calling primary'; fi
  rg -q 'separate terminal' "$TMP_ROOT/scuttle-primary-error" || fail 'scuttle did not explain the calling-primary refusal'
  rm "$FM_STATE_OVERRIDE/.lock"
  (cd "$FM_PROJECTS_OVERRIDE"; exec sleep 120) &
  writer=$!
  trap 'kill "$writer" 2>/dev/null || true; wait "$writer" 2>/dev/null || true' EXIT
  if bash "$ANCHOR_CLI" scuttle --anchor "$anchor" --confirm >/dev/null 2>&1; then fail 'scuttle deleted live unknown work'; fi
  kill -0 "$writer" || fail 'scuttle killed an unknown process'
  [ "$(< "$FM_PROJECTS_OVERRIDE/work")" = uncommitted ] && [ -f "$anchor/.firstmate/flagship.json" ] || fail 'refused scuttle deleted working state'
  kill "$writer"
  wait "$writer" 2>/dev/null || true
  trap - EXIT
  bash "$ANCHOR_CLI" scuttle --anchor "$anchor" --confirm >/dev/null
  pass 'scuttle refuses live unknown work and its calling primary without deleting data, then permits retry'
)

scuttling_a_cache_does_not_touch_other_harbors() (
  setup_harbors scuttle-cache
  bash "$ANCHOR_CLI" init --anchor "$FM_ANCHOR" --agent pi >/dev/null
  printf 'authoritative work\n' > "$FM_PROJECTS_OVERRIDE/work"
  bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --to laptop >/dev/null
  local calls
  calls=$(wc -l < "$FM_FIXTURE_WORLD/ssh-operations")
  bash "$ANCHOR_CLI" scuttle --anchor "$FM_ANCHOR" --confirm >/dev/null
  [ "$(wc -l < "$FM_FIXTURE_WORLD/ssh-operations")" = "$calls" ] || fail 'scuttle contacted a remote harbor'
  activate_harbor laptop
  bash "$ANCHOR_CLI" check --anchor "$FM_ANCHOR" >/dev/null || fail 'scuttle changed the remote anchor'
  [ "$(< "$FM_PROJECTS_OVERRIDE/work")" = 'authoritative work' ] || fail 'scuttle deleted another harbor payload'
  pass 'scuttling removes only the local cache and leaves its active remote vessel untouched'
)

replaced_anchor_locks_are_rejected() (
  local anchor="$TMP_ROOT/replaced-lock" fakebin="$TMP_ROOT/lock-fakebin"
  mkdir -p "$anchor" "$fakebin"
  configure "$anchor"
  export FM_TEST_REAL_FLOCK FM_TEST_REPLACED_LOCK="$anchor/.firstmate/flagship.lock"
  FM_TEST_REAL_FLOCK=$(command -v flock)
  cat > "$fakebin/flock" <<'SH'
#!/bin/sh
"$FM_TEST_REAL_FLOCK" "$@" || exit
rm -- "$FM_TEST_REPLACED_LOCK"
: > "$FM_TEST_REPLACED_LOCK"
SH
  chmod +x "$fakebin/flock"
  if PATH="$fakebin:$PATH" bash "$ANCHOR_CLI" init --anchor "$anchor" --agent pi >"$TMP_ROOT/replaced-lock-error" 2>&1; then fail 'operation accepted an unlinked old lock inode'; fi
  rg -q 'anchor lock changed' "$TMP_ROOT/replaced-lock-error" || fail 'stale lock refusal was not explained'
  [ ! -e "$anchor/.firstmate/flagship.json" ] && [ ! -e "$FM_HOME" ] || fail 'stale lock holder initialized state'
  pass 'an operation that acquired a replaced lock inode refuses before mutating vessel state'
)

setup_harbors() {
  export FM_FIXTURE_WORLD="$TMP_ROOT/$1" FM_FIXTURE_HARBOR=''
  export FM_REAL_RSYNC="$REAL_RSYNC"
  mkdir -p "$FM_FIXTURE_WORLD/fakebin"
  for host in desktop laptop third; do
    mkdir -p "$FM_FIXTURE_WORLD/hosts/$host/anchor/.firstmate" "$FM_FIXTURE_WORLD/hosts/$host/home/.local/share"
    ln -s "$ROOT" "$FM_FIXTURE_WORLD/hosts/$host/home/.local/share/firstmate"
  done
  for tool in ssh rsync uname; do
    printf '#!/bin/sh\nexec python3 "%s" %s "$@"\n' "$ROOT/tests/fixtures/fm-vessel-harbors.py" "$tool" > "$FM_FIXTURE_WORLD/fakebin/$tool"
    chmod +x "$FM_FIXTURE_WORLD/fakebin/$tool"
  done
  export PATH="$FM_FIXTURE_WORLD/fakebin:$PATH"
  configure "$FM_FIXTURE_WORLD/anchor with spaces"
  activate_harbor desktop
}

activate_harbor() {
  if [ -n "$FM_FIXTURE_HARBOR" ]; then
    mv "$FM_ANCHOR" "$FM_FIXTURE_WORLD/hosts/$FM_FIXTURE_HARBOR/anchor"
  fi
  mv "$FM_FIXTURE_WORLD/hosts/$1/anchor" "$FM_ANCHOR"
  export FM_FIXTURE_HARBOR=$1
}

sailing_copies_and_redirects_origin() (
  setup_harbors sailing
  local identity
  identity=$(bash "$ANCHOR_CLI" init --anchor "$FM_ANCHOR" --agent pi | jq -r .vessel_id)
  printf 'uncommitted work\n' > "$FM_HOME/projects/work"
  mkdir -p "$FM_HOME/pi/primary"
  printf 'conversation\n' > "$FM_HOME/pi/primary/session.jsonl"
  printf 'old socket\n' > "$FM_HOME/tmux/socket"
  mkdir -p "$FM_HOME/state/task.task-tmp/helm.s1.1.1/local"
  touch "$FM_HOME/state/task.task-tmp/helm.s1.1.1/local/launch.sh"
  mkdir -p "$FM_HOME/state/task.git-hooks"
  printf '#!/bin/sh\nexit 0\n' > "$FM_HOME/state/task.git-hooks/pre-commit"
  chmod 500 "$FM_HOME/state/task.git-hooks/pre-commit" "$FM_HOME/state/task.git-hooks"
  git init -q "$FM_HOME/projects/repo"
  printf 'tracked\n' > "$FM_HOME/projects/repo/file"
  git -C "$FM_HOME/projects/repo" add file
  git -c core.hooksPath=/dev/null -c user.name=Fixture -c user.email=fixture@example.invalid -C "$FM_HOME/projects/repo" commit -qm initial
  mkdir -p "$FM_HOME/cache"
  mv "$FM_HOME/projects/repo/.git/objects" "$FM_HOME/cache/git-objects"
  mkdir -p "$FM_HOME/projects/repo/.git/objects/info"
  printf '%s\n' "$FM_HOME/cache/git-objects" > "$FM_HOME/projects/repo/.git/objects/info/alternates"
  git -c core.hooksPath=/dev/null -C "$FM_HOME/projects/repo" worktree add -qb task "$TREEHOUSE_ROOT/task"
  printf 'uncommitted\n' > "$TREEHOUSE_ROOT/task/file"
  activate_harbor laptop
  bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --from desktop >/dev/null
  [ "$(< "$FM_HOME/projects/work")" = 'uncommitted work' ] || fail 'sailing lost working data'
  [ "$(< "$FM_HOME/pi/primary/session.jsonl")" = conversation ] || fail 'sailing lost primary history'
  [ ! -e "$FM_HOME/tmux/socket" ] || fail 'sailing copied host runtime sockets'
  [ ! -e "$FM_HOME/state/task.task-tmp/helm.s1.1.1/local" ] || fail 'sailing copied host Helm launch material'
  [ "$(git -C "$TREEHOUSE_ROOT/task" status --porcelain)" = ' M file' ] && [ "$(< "$TREEHOUSE_ROOT/task/file")" = uncommitted ] || fail 'linked Git worktree or uncommitted changes were lost'
  [ -x "$FM_HOME/state/task.git-hooks/pre-commit" ] && [ "$(stat -c %a "$FM_HOME/state/task.git-hooks")" = 500 ] || fail 'managed Git hook permissions changed'
  jq -e --arg id "$identity" '.vessel_id == $id and .anchored and .harbor == "laptop" and .last_known_harbor == "laptop" and (.known_harbors | sort) == ["desktop","laptop"]' "$FM_ANCHOR/.firstmate/flagship.json" >/dev/null || fail 'arrival did not record identity and harbors'
  jq -e '.anchored == false and .last_known_harbor == "laptop"' "$FM_FIXTURE_WORLD/hosts/desktop/anchor/.firstmate/flagship.json" >/dev/null || fail 'origin still permits local launch'
  [ -f "$FM_FIXTURE_WORLD/hosts/desktop/anchor/.firstmate/flagship/projects/work" ] || fail 'sailing deleted origin data'
  bash "$ANCHOR_CLI" check --anchor "$FM_ANCHOR" >/dev/null || fail 'arrived vessel cannot launch'
  chmod u+w "$FM_HOME/state/task.git-hooks" "$FM_FIXTURE_WORLD/hosts/desktop/anchor/.firstmate/flagship/state/task.git-hooks"
  pass 'core copies a stopped vessel at the same path and redirects its origin before arrival'
)

sailing_follows_hints_and_syncs_inactive_cache() (
  setup_harbors hints
  local cache_inode unchanged_inode
  local -a leftovers
  bash "$ANCHOR_CLI" init --anchor "$FM_ANCHOR" --agent pi >/dev/null
  printf 'original\n' > "$FM_HOME/projects/work"
  printf 'delete me\n' > "$FM_HOME/projects/obsolete"
  printf 'unchanged\n' > "$FM_HOME/projects/unchanged"
  printf 'old socket\n' > "$FM_HOME/tmux/socket"
  printf 'old pid\n' > "$FM_HOME/state/.lock"
  cache_inode=$(stat -c %i "$FM_HOME")
  unchanged_inode=$(stat -c %i "$FM_HOME/projects/unchanged")
  activate_harbor laptop
  bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --from desktop >/dev/null
  activate_harbor third
  bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --from laptop >/dev/null
  printf 'latest\n' > "$FM_HOME/projects/work"
  rm "$FM_HOME/projects/obsolete"
  activate_harbor desktop
  : > "$FM_FIXTURE_WORLD/calls"
  bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" >/dev/null
  [ "$(head -n 1 "$FM_FIXTURE_WORLD/calls")" = laptop ] || fail 'last-known harbor was not queried first'
  [ "$(< "$FM_HOME/projects/work")" = latest ] || fail 'newer harbor hints did not locate the vessel'
  [ "$(stat -c %i "$FM_HOME")" = "$cache_inode" ] || fail 'sailing replaced the cache rather than syncing the same target'
  [ "$(stat -c %i "$FM_HOME/projects/unchanged")" = "$unchanged_inode" ] || fail 'incremental sync rewrote an unchanged file'
  [ ! -e "$FM_HOME/projects/obsolete" ] || fail 'sync did not delete a file removed at the docked source'
  [ ! -e "$FM_HOME/tmux/socket" ] && [ ! -e "$FM_HOME/state/.lock" ] || fail 'sync retained excluded stale runtime files'
  shopt -s nullglob dotglob
  leftovers=("$FM_ANCHOR"/.firstmate/*)
  [ "${#leftovers[@]}" -eq 3 ] || fail 'sync created files outside the payload, record and lock'
  jq -e '(.known_harbors | sort) == ["desktop","laptop","third"] and .anchored' "$FM_ANCHOR/.firstmate/flagship.json" >/dev/null || fail 'known harbors did not converge'
  pass 'sailing follows hints and incrementally mirrors the same inactive cache including deletions'
)

failed_copy_can_retry_without_launching() (
  setup_harbors copy-failure
  bash "$ANCHOR_CLI" init --anchor "$FM_ANCHOR" --agent pi >/dev/null
  printf 'keep\n' > "$FM_HOME/projects/work"
  activate_harbor laptop
  touch "$FM_FIXTURE_WORLD/fail-copy"
  if bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --from desktop >/dev/null 2>&1; then fail 'failed rsync reported success'; fi
  jq -e '.anchored == false' "$FM_ANCHOR/.firstmate/flagship.json" >/dev/null || fail 'failed copy activated the destination'
  jq -e '.anchored == false and .sailing_to == "laptop"' "$FM_FIXTURE_WORLD/hosts/desktop/anchor/.firstmate/flagship.json" >/dev/null || fail 'source was not reserved for retry'
  if bash "$ANCHOR_CLI" run --anchor "$FM_ANCHOR" -- touch "$FM_FIXTURE_WORLD/launched" >/dev/null 2>&1; then fail 'failed arrival launched work'; fi
  [ ! -e "$FM_FIXTURE_WORLD/launched" ] || fail 'failed arrival ran its command'
  rm "$FM_FIXTURE_WORLD/fail-copy"
  bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" >/dev/null
  [ "$(< "$FM_HOME/projects/work")" = keep ] || fail 'retry did not recover source data'
  pass 'failed copies leave both ends inactive and retry at the same destination'
)

lost_origin_ack_does_not_activate_destination() (
  setup_harbors ack-failure
  bash "$ANCHOR_CLI" init --anchor "$FM_ANCHOR" --agent pi >/dev/null
  activate_harbor laptop
  touch "$FM_FIXTURE_WORLD/desktop.fail-commit-after"
  if bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --from desktop >/dev/null 2>&1; then fail 'lost origin acknowledgement reported success'; fi
  jq -e '.anchored == false' "$FM_ANCHOR/.firstmate/flagship.json" >/dev/null || fail 'destination activated without origin acknowledgement'
  jq -e '.anchored == false and .last_known_harbor == "laptop" and (has("sailing_to") | not)' "$FM_FIXTURE_WORLD/hosts/desktop/anchor/.firstmate/flagship.json" >/dev/null || fail 'fixture did not commit before losing its acknowledgement'
  rm "$FM_FIXTURE_WORLD/desktop.fail-commit-after"
  bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" >/dev/null
  bash "$ANCHOR_CLI" check --anchor "$FM_ANCHOR" >/dev/null || fail 'committed origin could not be retried'
  pass 'lost origin acknowledgement keeps arrival inactive and permits a safe retry'
)

sailing_falls_back_when_last_known_is_unreachable() (
  setup_harbors fallback
  bash "$ANCHOR_CLI" init --anchor "$FM_ANCHOR" --agent pi >/dev/null
  jq '.harbor="laptop" | .anchored=false | .last_known_harbor="offline" | .known_harbors=["desktop","laptop","offline"]' "$FM_ANCHOR/.firstmate/flagship.json" > "$FM_FIXTURE_WORLD/hosts/laptop/anchor/.firstmate/flagship.json"
  activate_harbor laptop
  bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" >/dev/null
  [ "$(head -n 1 "$FM_FIXTURE_WORLD/calls")" = offline ] || fail 'last-known harbor was not attempted'
  bash "$ANCHOR_CLI" check --anchor "$FM_ANCHOR" >/dev/null || fail 'known harbor fallback did not arrive'
  pass 'an unreachable last-known harbor falls back to another known harbor'
)

sailing_never_adopts_an_unrelated_vessel() (
  setup_harbors wrong-vessel
  bash "$ANCHOR_CLI" init --anchor "$FM_ANCHOR" --agent pi >/dev/null
  jq '.harbor="laptop" | .anchored=false | .known_harbors=["desktop","laptop"]' "$FM_ANCHOR/.firstmate/flagship.json" > "$FM_FIXTURE_WORLD/hosts/laptop/anchor/.firstmate/flagship.json"
  jq '.vessel_id="12345678-1234-4234-8234-123456789abc"' "$FM_ANCHOR/.firstmate/flagship.json" > "$FM_FIXTURE_WORLD/changed"
  mv "$FM_FIXTURE_WORLD/changed" "$FM_ANCHOR/.firstmate/flagship.json"
  activate_harbor laptop
  mkdir -p "$FM_HOME"
  printf 'keep local work\n' > "$FM_HOME/local-work"
  cp "$FM_ANCHOR/.firstmate/flagship.json" "$FM_FIXTURE_WORLD/before"
  if bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" >/dev/null 2>&1; then fail 'another vessel was adopted at the same path'; fi
  cmp -s "$FM_ANCHOR/.firstmate/flagship.json" "$FM_FIXTURE_WORLD/before" || fail 'failed lookup changed local hints'
  [ "$(< "$FM_HOME/local-work")" = 'keep local work' ] || fail 'failed lookup overwrote local work'
  pass 'failed identity lookup preserves local work and never creates a replacement vessel'
)

sailing_refuses_conflicting_anchored_copies() (
  setup_harbors conflict
  bash "$ANCHOR_CLI" init --anchor "$FM_ANCHOR" --agent pi >/dev/null
  jq '.harbor="laptop" | .anchored=false | .last_known_harbor="offline" | .known_harbors=["desktop","laptop","third","offline"]' "$FM_ANCHOR/.firstmate/flagship.json" > "$FM_FIXTURE_WORLD/hosts/laptop/anchor/.firstmate/flagship.json"
  jq '.harbor="third" | .last_known_harbor="third" | .known_harbors=["desktop","laptop","third"]' "$FM_ANCHOR/.firstmate/flagship.json" > "$FM_FIXTURE_WORLD/hosts/third/anchor/.firstmate/flagship.json"
  "$FM_REAL_RSYNC" -a "$FM_HOME/" "$FM_FIXTURE_WORLD/hosts/third/anchor/.firstmate/flagship/"
  activate_harbor laptop
  if bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" >/dev/null 2>&1; then fail 'conflicting anchored copies were chosen arbitrarily'; fi
  jq -e '.anchored' "$FM_FIXTURE_WORLD/hosts/desktop/anchor/.firstmate/flagship.json" >/dev/null || fail 'conflict deactivated an origin'
  jq -e '.anchored' "$FM_FIXTURE_WORLD/hosts/third/anchor/.firstmate/flagship.json" >/dev/null || fail 'conflict deactivated another origin'
  [ ! -e "$FM_HOME" ] || fail 'conflict copied a payload'
  pass 'conflicting anchored copies stop discovery without choosing or deactivating either'
)

sailing_refuses_source_changes_before_copy() (
  setup_harbors changed-source
  bash "$ANCHOR_CLI" init --anchor "$FM_ANCHOR" --agent pi >/dev/null
  activate_harbor laptop
  touch "$FM_FIXTURE_WORLD/desktop.change-source"
  if bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --from desktop >"$FM_FIXTURE_WORLD/error" 2>&1; then fail 'changed origin was copied'; fi
  rg -q 'source changed; rediscover before sailing' "$FM_FIXTURE_WORLD/error" || fail 'origin refusal reason was hidden'
  rg -q 'desktop.*prepare.*exit 1' "$FM_FIXTURE_WORLD/error" || fail 'origin refusal lost its harbor, operation or exit status'
  jq -e '.anchored and (.known_harbors | index("unseen") != null)' "$FM_FIXTURE_WORLD/hosts/desktop/anchor/.firstmate/flagship.json" >/dev/null || fail 'source-change fixture did not run or source was deactivated'
  [ ! -e "$FM_ANCHOR/.firstmate/flagship.json" ] && [ ! -e "$FM_HOME" ] || fail 'changed source created local vessel state'
  pass 'a changed source is rejected before copying or deactivating it'
)

sailing_does_not_confuse_ssh_aliases_with_multiple_holders() (
  setup_harbors aliases
  bash "$ANCHOR_CLI" init --anchor "$FM_ANCHOR" --agent pi >/dev/null
  jq '.harbor="laptop" | .anchored=false | .last_known_harbor="offline" | .known_harbors=["desktop","work","laptop","offline"]' "$FM_ANCHOR/.firstmate/flagship.json" > "$FM_FIXTURE_WORLD/hosts/laptop/anchor/.firstmate/flagship.json"
  activate_harbor laptop
  bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" >/dev/null
  bash "$ANCHOR_CLI" check --anchor "$FM_ANCHOR" >/dev/null || fail 'SSH aliases were treated as conflicting holders'
  pass 'multiple SSH names for one harbor do not create a false conflict'
)

pending_arrival_never_exports_its_cache() (
  setup_harbors pending-arrival
  bash "$ANCHOR_CLI" init --anchor "$FM_ANCHOR" --agent pi >/dev/null
  printf 'old copy\n' > "$FM_HOME/projects/work"
  activate_harbor laptop
  bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --from desktop >/dev/null
  activate_harbor desktop
  bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" >/dev/null
  printf 'latest work\n' > "$FM_HOME/projects/work"
  activate_harbor laptop
  touch "$FM_FIXTURE_WORLD/desktop.fail-commit-after"
  if bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" >/dev/null 2>&1; then fail 'lost acknowledgement reported arrival'; fi
  activate_harbor desktop
  if bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" >/dev/null 2>&1; then fail 'pending destination exported its cache before becoming anchored'; fi
  [ "$(< "$FM_HOME/projects/work")" = 'latest work' ] || fail 'latest origin data was replaced by an old destination copy'
  activate_harbor laptop
  rm "$FM_FIXTURE_WORLD/desktop.fail-commit-after"
  bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" >/dev/null
  [ "$(< "$FM_HOME/projects/work")" = 'latest work' ] || fail 'pending arrival did not recover the latest data'
  pass 'an unfinished arrival cannot export its cache as a docked vessel'
)

harbor_names_are_lowercase_and_unique() (
  setup_harbors lowercase
  printf '%s\n' '{"desktop":"DeSkToP","laptop":"LaPtOp"}' > "$FM_FIXTURE_WORLD/hostnames.json"
  bash "$ANCHOR_CLI" init --anchor "$FM_ANCHOR" --agent pi > "$FM_FIXTURE_WORLD/initialized"
  jq -e '.harbor == "desktop" and .last_known_harbor == "desktop" and .known_harbors == ["desktop"]' "$FM_FIXTURE_WORLD/initialized" >/dev/null || fail 'initial hostname was not lowercase'
  jq '.harbor="DeSkToP" | .last_known_harbor="DESKTOP" | .known_harbors=["DESKTOP","desktop","LAPTOP","laptop","CaseUser@DESKTOP","CaseUser@desktop"]' "$FM_ANCHOR/.firstmate/flagship.json" > "$FM_FIXTURE_WORLD/old-case"
  cp "$FM_FIXTURE_WORLD/old-case" "$FM_ANCHOR/.firstmate/flagship.json"
  bash "$ANCHOR_CLI" check --anchor "$FM_ANCHOR" >/dev/null || fail 'mixed-case existing record was refused'
  cmp -s "$FM_ANCHOR/.firstmate/flagship.json" "$FM_FIXTURE_WORLD/old-case" || fail 'read-only checking rewrote metadata'
  bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" >/dev/null
  jq -e '.harbor == "desktop" and .last_known_harbor == "desktop" and .known_harbors == ["desktop","laptop","CaseUser@desktop"]' "$FM_ANCHOR/.firstmate/flagship.json" >/dev/null || fail 'local sailing did not normalize and deduplicate existing records'
  activate_harbor laptop
  bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --from DESKTOP >/dev/null
  [ "$(head -n 1 "$FM_FIXTURE_WORLD/calls")" = desktop ] || fail 'SSH destination was not normalized'
  jq -e '.harbor == "laptop" and .last_known_harbor == "laptop" and .known_harbors == ["desktop","laptop","CaseUser@desktop"]' "$FM_ANCHOR/.firstmate/flagship.json" >/dev/null || fail 'arrival routing names are not lowercase and unique'
  jq -e '.last_known_harbor == "laptop"' "$FM_FIXTURE_WORLD/hosts/desktop/anchor/.firstmate/flagship.json" >/dev/null || fail 'origin redirect was not normalized'
  pass 'harbor names normalize to lowercase and deduplicate without changing SSH user names'
)

inactive_cache_is_not_an_authoritative_source() (
  setup_harbors inactive-source
  bash "$ANCHOR_CLI" init --anchor "$FM_ANCHOR" --agent pi >/dev/null
  printf 'cached old work\n' > "$FM_HOME/projects/work"
  activate_harbor laptop
  bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --from desktop >/dev/null
  printf 'current work\n' > "$FM_HOME/projects/work"
  mv "$FM_ANCHOR" "$FM_FIXTURE_WORLD/parked-current-copy"
  mkdir "$FM_ANCHOR"
  if bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --from desktop >/dev/null 2>&1; then fail 'undocked origin cache was treated as an anchored source'; fi
  [ ! -e "$FM_HOME" ] || fail 'failed discovery copied an undocked cache'
  [ "$(< "$FM_FIXTURE_WORLD/parked-current-copy/.firstmate/flagship/projects/work")" = 'current work' ] || fail 'current work was modified'
  pass 'an undocked cache is not a source without a matching pending arrival'
)

stale_tmux_socket_does_not_block_recovery() (
  local mode anchor socket output
  for mode in aheadfull launch; do
    anchor="$TMP_ROOT/stale-tmux-$mode"
    mkdir -p "$anchor"
    configure "$anchor"
    bash "$ANCHOR_CLI" init --anchor "$anchor" --agent pi >/dev/null
    bash "$ANCHOR_CLI" allstop --anchor "$anchor" >/dev/null 2>"$anchor/stop.log" || fail "allstop failed: $(< "$anchor/stop.log")"
    socket="$TMUX_TMPDIR/tmux-$(id -u)/default"
    mkdir -p "${socket%/*}"
    python3 -c 'import socket, sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1])' "$socket"
    [ -S "$socket" ] || fail 'test did not leave a stale socket'
    bash "$ANCHOR_CLI" allstop --anchor "$anchor" >/dev/null || fail 'allstop refused a stale socket'
    if [ "$mode" = launch ]; then
      output=$(bash "$ANCHOR_CLI" open --anchor "$anchor" --agent pi -- \
        bash "$ANCHOR_CLI" aheadfull --anchor "$anchor" --if-pending -- touch "$anchor/launched" 2>&1) || fail "launch refused a stale socket: $output"
      [ -f "$anchor/launched" ] || fail 'launch did not run after recovery'
    else
      output=$(bash "$ANCHOR_CLI" aheadfull --anchor "$anchor" 2>&1) || fail "aheadfull refused a stale socket: $output"
    fi
    jq -e '.body.phase == "complete"' "$FM_STATE_OVERRIDE/.vessel-recovery.json" >/dev/null || fail "$mode did not complete recovery"
  done
  pass 'aheadfull and launch recover when the vessel tmux socket outlives its server'
)

legacy_stop_without_evidence_refuses() (
  local anchor="$TMP_ROOT/recovery-legacy" output
  mkdir -p "$anchor"
  configure "$anchor"
  bash "$ANCHOR_CLI" init --anchor "$anchor" --agent pi >/dev/null
  printf 'window=firstmate:fm-old\nharness=pi\nkind=ship\n' > "$FM_STATE_OVERRIDE/old.meta"
  if output=$(bash "$ANCHOR_CLI" aheadfull --anchor "$anchor" 2>&1); then fail 'resumed a legacy record without stop evidence'; fi
  assert_contains "$output" 'old: no allstop receipt' 'resume must name the evidence missing for an already-stopped legacy task'
  [ -f "$FM_STATE_OVERRIDE/old.meta" ] || fail 'legacy refusal removed the task record'
  bash "$ANCHOR_CLI" aheadfull --anchor "$anchor" --if-pending -- touch "$TMP_ROOT/legacy-launch" || fail 'ordinary launch without a receipt was refused'
  [ -f "$TMP_ROOT/legacy-launch" ] || fail 'ordinary launch did not run its command'
  pass 'explicit resume requires evidence for legacy records; ordinary launch without a receipt still works'
)

recovery_fixture() {
  local anchor="${3:-$1/a}" tool mode dir
  export FM_TEST_RECOVERY_WORLD=$1
  mkdir -p "$anchor" "$1/core/bin" "$1/fakebin"
  configure "$anchor"
  bash "$ANCHOR_CLI" init --anchor "$anchor" --agent pi >/dev/null
  cp "$ROOT/bin/"fm-{anchor.sh,vessel.py,vessel-lock-lib.sh,busy-lib.sh,wake-lib.sh,path-lib.sh,tmux-worker.py} "$ROOT/bin/"fm_{helm,raise_anchor,vessel_recovery}.py "$1/core/bin/"
  for dir in 'fakebin/tmux tmux' 'fakebin/no-mistakes daemon' 'core/bin/fm-control.sh control' 'core/bin/fm-watch-arm.sh watch' 'core/bin/fm-crew-state.sh crew'; do
    read -r tool mode <<< "$dir"
    printf '#!/bin/sh\nexec python3 "%s/tests/fixtures/fm-vessel-recovery.py" %s "$@"\n' "$ROOT" "$mode" > "$1/$tool"
    chmod +x "$1/$tool"
  done
  # shellcheck disable=SC2016 # $2 is expanded by the generated backend function.
  printf 'fm_backend_agent_state() { python3 "%s/tests/fixtures/fm-vessel-recovery.py" agent "$2"; }\n' "$ROOT" > "$1/core/bin/fm-backend.sh"
  export PATH="$1/fakebin:$PATH"
  fm_git_init_commit "$FM_PROJECTS_OVERRIDE/project"
  touch "$1/validation-running"
  env -i "$(command -v sleep)" 120 & recovery_server=$!
  env -i "$(command -v sleep)" 120 & recovery_replacement=$!
  env -i "$(command -v sleep)" 120 & recovery_pane=$!
  trap 'kill "$recovery_server" "$recovery_replacement" "$recovery_pane" 2>/dev/null || true; wait "$recovery_server" "$recovery_replacement" "$recovery_pane" 2>/dev/null || true' EXIT
  jq -n --argjson original "$recovery_server" --argjson next "$recovery_replacement" --argjson pane "$recovery_pane" '
    {pid:$original, replacement_pid:$next, pane_pid:$pane, sessions:[], panes:{}}' > "$1/tmux.json"
  recovery_add_task "$1" dirty "${2:-firstmate}"
  recovery_add_task "$1" parked firstmate
  printf 'unsaved edits\n' > "$TREEHOUSE_ROOT/dirty/file"
  printf 'captain decision pending at https://example.invalid/pull/7\n' > "$FM_STATE_OVERRIDE/parked.status"
  recovery_socket="$TMUX_TMPDIR/tmux-$(id -u)/default"
  mkdir -p "${recovery_socket%/*}"
  recovery_bind_socket
  recovery_cli="$1/core/bin/fm-anchor.sh"
}

recovery_add_task() {
  local world=$1 task=$2 session=$3 project="$FM_PROJECTS_OVERRIDE/project" wt="$TREEHOUSE_ROOT/$2"
  git -C "$project" worktree add --quiet -b "branch-$task" "$wt"
  mkdir -p "$FM_DATA_OVERRIDE/$task"
  printf 'original instructions\n' > "$FM_DATA_OVERRIDE/$task/brief.md"
  printf 'window=%s:fm-%s\nworktree=%s\nproject=%s\nkind=ship\nharness=pi\nmode=local-only\nbranch=branch-%s\n' \
    "$session" "$task" "$wt" "$project" "$task" > "$FM_STATE_OVERRIDE/$task.meta"
  jq --arg session "$session" --arg endpoint "$session:fm-$task" --arg path "$wt" '
    .sessions |= (. + [$session] | unique) |
    .panes[$endpoint] = {index:(.panes | length + 1),pid:.pane_pid,cwd:$path,state:"alive"}' \
    "$world/tmux.json" > "$world/next.json"
  mv "$world/next.json" "$world/tmux.json"
}

recovery_bind_socket() {
  python3 -c 'import socket, sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1])' "$recovery_socket"
}

incomplete_stop_cannot_admit_new_writers() (
  local world="$TMP_ROOT/incomplete-writer" pid output
  local recovery_server recovery_replacement recovery_pane recovery_socket recovery_cli
  recovery_fixture "$world"
  env -i FM_HOME="$FM_HOME" /bin/sleep 60 & pid=$!
  if bash "$recovery_cli" allstop --anchor "$FM_ANCHOR" >/dev/null 2>&1; then
    kill "$pid"; fail 'allstop ignored a surviving scoped writer'
  fi
  output=$(bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" --if-pending -- touch "$world/primary" 2>&1) || fail 'incomplete task recovery blocked access to its supervisor'
  [ -f "$world/primary" ] && [ ! -e "$world/launches" ] || fail 'incomplete shutdown started a replacement over the surviving writer'
  if output=$(bash "$ROOT/bin/fm-control.sh" dirty relaunch --note 'Do not start over the surviving writer.' 2>&1); then
    kill "$pid"; fail 'ordinary control bypassed the incomplete stop'
  fi
  assert_contains "$output" 'shutdown is incomplete' 'ordinary control must name the actual prerequisite'
  kill "$pid"; wait "$pid" 2>/dev/null || true
  bash "$recovery_cli" allstop --anchor "$FM_ANCHOR" >/dev/null || fail 'allstop could not finish after the writer stopped'
  bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" >/dev/null || fail 'completed shutdown could not recover'
  [ "$(< "$world/launches")" = dirty ] || fail 'verified stop did not recover exactly once'
  pass 'supervisor access does not allow new writers over an incomplete shutdown'
)

completed_retry_does_not_restore_obsolete_fleet_constraints() (
  local world="$TMP_ROOT/retry-after-cleanup"
  local recovery_server recovery_replacement recovery_pane recovery_socket recovery_cli
  recovery_fixture "$world"
  recovery_add_task "$world" later firstmate
  bash "$recovery_cli" allstop --anchor "$FM_ANCHOR" >/dev/null || fail 'initial allstop failed'
  touch "$world/dirty-backlog-done"
  bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" >/dev/null 2>&1 || fail 'initial deferral failed'
  rm "$world/dirty-backlog-done" "$FM_STATE_OVERRIDE/later.meta"
  touch "$world/fail-launch"
  if python3 - "$world/core/bin" "$FM_ANCHOR" <<'PY'
import fcntl, json, sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
from fm_vessel_recovery import Recovery
anchor = Path(sys.argv[2])
record = json.loads((anchor / ".firstmate/flagship.json").read_text())
with (anchor / ".firstmate/flagship.lock").open() as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    recovery = Recovery(anchor, record, lock.fileno())
    recovery.retry_deferred("dirty", recovery.receipt["tasks"]["dirty"])
PY
  then fail 'publication crash did not interrupt the individual retry'; fi
  jq -e '.body.phase == "complete" and .body.tasks.dirty.attention' "$FM_STATE_OVERRIDE/.vessel-recovery.json" >/dev/null || fail 'individual retry revived the historical fleet transaction'
  bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" >/dev/null || fail 'unrelated cleanup stranded the interrupted retry'
  [ "$(< "$world/launches")" = $'later\ndirty' ] || fail 'interrupted retry duplicated the published worker'
  pass 'individual recovery survives a crash after unrelated tasks have been cleaned up'
)

original_server_adopts_its_recovery_window_after_a_crash() (
  local world="$TMP_ROOT/original-server-window"
  local recovery_server recovery_replacement recovery_pane recovery_socket recovery_cli
  recovery_fixture "$world"
  touch "$world/fail-server-stop"
  if bash "$recovery_cli" allstop --anchor "$FM_ANCHOR" >/dev/null 2>&1; then fail 'server stop refusal was ignored'; fi
  jq 'del(.panes["firstmate:fm-dirty"])' "$world/tmux.json" > "$world/next.json"
  mv "$world/next.json" "$world/tmux.json"
  touch "$world/fail-window"
  if bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" >/dev/null 2>&1; then fail 'window publication crash did not interrupt recovery'; fi
  bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" >/dev/null || fail 'original server rejected its own recovery-tagged window'
  [ "$(< "$world/launches")" = dirty ] || fail 'window recovery did not launch exactly once'
  pass 'recovery tokens bridge window publication crashes on both original and replacement servers'
)

stop_proof_is_bound_to_the_worker_generation() (
  local world="$TMP_ROOT/proof-binding" mode
  local recovery_server recovery_replacement recovery_pane recovery_socket recovery_cli
  recovery_fixture "$world"
  bash "$recovery_cli" allstop --anchor "$FM_ANCHOR" >/dev/null || fail 'initial allstop failed'
  bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" >/dev/null || fail 'initial aheadfull failed'
  cp "$FM_STATE_OVERRIDE/parked.meta" "$world/original.meta"
  cp "$FM_STATE_OVERRIDE/.vessel-recovery.json" "$world/original.receipt"
  for mode in generation terminal transaction identity checksum; do
    cp "$world/original.meta" "$FM_STATE_OVERRIDE/parked.meta"
    cp "$world/original.receipt" "$FM_STATE_OVERRIDE/.vessel-recovery.json"
    case "$mode" in
      generation) printf 'spawn_gen=new-worker\n' >> "$FM_STATE_OVERRIDE/parked.meta" ;;
      terminal) printf 'tmux_worker_terminal=changed\n' >> "$FM_STATE_OVERRIDE/parked.meta" ;;
      transaction) printf 'control_relaunch_tx=%s\n' "$(jq -r .body.token "$world/original.receipt")" >> "$FM_STATE_OVERRIDE/parked.meta" ;;
      identity) printf 'home=/another-home\n' >> "$FM_STATE_OVERRIDE/parked.meta" ;;
      checksum) printf '{}\n' > "$FM_STATE_OVERRIDE/.vessel-recovery.json" ;;
    esac
    if python3 "$ROOT/bin/fm-vessel.py" _worker-stopped --anchor "$FM_ANCHOR" --task-record "$FM_STATE_OVERRIDE/parked.meta" >/dev/null 2>&1; then
      fail "stop proof survived changed $mode"
    fi
  done
  cp "$world/original.meta" "$FM_STATE_OVERRIDE/parked.meta"
  cp "$world/original.receipt" "$FM_STATE_OVERRIDE/.vessel-recovery.json"
  rm "$FM_STATE_OVERRIDE/dirty.meta"
  python3 "$ROOT/bin/fm-vessel.py" _worker-stopped --anchor "$FM_ANCHOR" --task-record "$FM_STATE_OVERRIDE/parked.meta" || fail 'unrelated task cleanup invalidated a valid stop proof'
  pass 'stop evidence expires on identity, generation, terminal or publication changes but not unrelated cleanup'
)

disappearing_pane_can_finish_allstop() (
  local mode=${1:-recorded} world="$TMP_ROOT/missing-during-stop-${1:-recorded}" terminal output pid
  local recovery_server recovery_replacement recovery_pane recovery_socket recovery_cli
  recovery_fixture "$world"
  env -i FM_HOME="$FM_HOME" "$(command -v setsid)" /bin/sleep 60 & pid=$!
  for _ in $(seq 1 50); do
    terminal=$(python3 "$ROOT/bin/fm-tmux-worker.py" record "$pid" 2>/dev/null) && break
    sleep .02
  done
  [ -n "$terminal" ] || fail 'fixture terminal did not start'
  if [ "$mode" = recorded ]; then
    printf 'tmux_worker_terminal=%s\n' "$terminal" >> "$FM_STATE_OVERRIDE/dirty.meta"
  fi
  touch "$world/refuse-stop"
  if bash "$recovery_cli" allstop --anchor "$FM_ANCHOR" >/dev/null 2>&1; then fail 'stop refusal was ignored'; fi
  jq 'del(.panes["firstmate:fm-dirty"])' "$world/tmux.json" > "$world/next.json"
  mv "$world/next.json" "$world/tmux.json"
  if bash "$recovery_cli" allstop --anchor "$FM_ANCHOR" >/dev/null 2>&1; then
    kill "$pid"; fail 'a detached live terminal was mistaken for stopped'
  fi
  kill "$pid"; wait "$pid" 2>/dev/null || true
  output=$(bash "$recovery_cli" allstop --anchor "$FM_ANCHOR" 2>&1) || fail "proven terminal absence could not finish allstop: $output"
  bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" >/dev/null || fail 'reconciled stop could not resume'
  [ "$(< "$world/launches")" = dirty ] || fail 'recovery did not restore the missing worker exactly once'
  pass 'a pane lost during shutdown is reconciled using actual terminal absence, never its missing label'
)

disappearing_legacy_pane_can_finish_allstop() (
  disappearing_pane_can_finish_allstop legacy
)

waiting_disposition_is_rechecked() (
  local world="$TMP_ROOT/wait-cleared"
  local recovery_server recovery_replacement recovery_pane recovery_socket recovery_cli
  recovery_fixture "$world"
  touch "$world/dirty-paused"
  bash "$recovery_cli" allstop --anchor "$FM_ANCHOR" >/dev/null || fail 'initial allstop failed'
  touch "$world/parked-wait-cleared"
  bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" >/dev/null || fail 'cleared waiting disposition blocked recovery'
  [ "$(< "$world/launches")" = $'dirty\nparked' ] || fail 'a historical pause or completed wait permanently stranded a worker'
  pass 'a declared pause is not validation custody, and waiting ownership is rechecked before recovery'
)

stale_deferred_receipt_cannot_target_a_new_worker() (
  local world="$TMP_ROOT/reused-deferred" output
  local recovery_server recovery_replacement recovery_pane recovery_socket recovery_cli
  recovery_fixture "$world"
  bash "$recovery_cli" allstop --anchor "$FM_ANCHOR" >/dev/null || fail 'initial allstop failed'
  touch "$world/dirty-backlog-done"
  bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" >/dev/null 2>&1 || fail 'initial deferral failed'
  printf 'spawn_gen=a-new-incarnation\n' >> "$FM_STATE_OVERRIDE/dirty.meta"
  output=$(bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" 2>&1) || fail 'stale deferral blocked the new worker'
  assert_not_contains "$output" 'work saved in:' 'old receipt offered a restart/discard for a new worker'
  jq -e '(.body.tasks.dirty.deferred // false) == false' "$FM_STATE_OVERRIDE/.vessel-recovery.json" >/dev/null || fail 'stale mutation authority was retained'
  [ -f "$TREEHOUSE_ROOT/dirty/file" ] && [ ! -e "$world/launches" ] || fail 'stale deferral acted on the current worker'
  pass 'completed recovery retires deferred actions when the task ID belongs to a new incarnation'
)

interactive_retry_uses_the_same_recovery_protocol() (
  local world="$TMP_ROOT/retry-protocol" output
  local recovery_server recovery_replacement recovery_pane recovery_socket recovery_cli
  recovery_fixture "$world"
  bash "$recovery_cli" allstop --anchor "$FM_ANCHOR" >/dev/null || fail 'initial allstop failed'
  touch "$world/dirty-backlog-done"
  bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" >/dev/null 2>&1 || fail 'initial deferral failed'
  rm "$world/dirty-backlog-done"
  touch "$world/session-end-only"
  output=$(python3 - "$world/core/bin" "$FM_ANCHOR" <<'PY'
import fcntl, io, json, sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
from fm_vessel_recovery import Recovery
anchor = Path(sys.argv[2])
record = json.loads((anchor / ".firstmate/flagship.json").read_text())
with (anchor / ".firstmate/flagship.lock").open() as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    class Terminal(io.StringIO):
        def write(self, text):
            return len(text)
    recovery = Recovery(anchor, record, lock.fileno())
    recovery.settle_stopped(["dirty"], Terminal("r\nr\n"))
PY
  ) || fail "interactive retry failed: $output"
  [ "$(< "$world/launches")" = dirty ] || fail 'interactive retry duplicated an unacknowledged replacement'
  jq -e '.body.tasks.dirty.attention and (.body.tasks.dirty.acknowledged_tx == null)' "$FM_STATE_OVERRIDE/.vessel-recovery.json" >/dev/null || fail 'session-end alone was credited as processing recovered instructions'
  rm "$world/session-end-only"
  bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" >/dev/null || fail 'published-but-dead retry could not recover'
  [ "$(< "$world/launches")" = $'dirty\ndirty' ] || fail 'the verified-dead worker was not retried exactly once'
  pass 'interactive retry preserves publication and requires real turn evidence before reporting success'
)

harness_without_native_events_does_not_wait_forever() (
  local world="$TMP_ROOT/no-native-writer" output
  local recovery_server recovery_replacement recovery_pane recovery_socket recovery_cli
  recovery_fixture "$world"
  python3 - "$FM_STATE_OVERRIDE/dirty.meta" <<'PY'
from pathlib import Path
import sys
path = Path(sys.argv[1])
path.write_text(path.read_text().replace("harness=pi", "harness=muse"))
PY
  bash "$recovery_cli" allstop --anchor "$FM_ANCHOR" >/dev/null || fail 'initial allstop failed'
  output=$(bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" 2>&1) || fail 'runtime without native event support blocked recovery'
  assert_contains "$output" 'does not expose native turn acknowledgement' 'recovery invented stronger acknowledgement than the runtime provides'
  jq -e '.body.tasks.dirty.acknowledgement == "process"' "$FM_STATE_OVERRIDE/.vessel-recovery.json" >/dev/null || fail 'process-only evidence was not recorded honestly'
  pass 'a runtime without a semantic writer uses confirmed process evidence rather than an impossible acknowledgement'
)

uncertain_worker_does_not_strand_others() (
  local world="$TMP_ROOT/uncertain-worker" output
  local recovery_server recovery_replacement recovery_pane recovery_socket recovery_cli
  recovery_fixture "$world"
  recovery_add_task "$world" later firstmate
  bash "$recovery_cli" allstop --anchor "$FM_ANCHOR" >/dev/null || fail 'initial allstop failed'
  touch "$world/ambiguous-before-publication"
  output=$(bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" --if-pending -- touch "$world/primary" 2>&1) \
    || fail "one uncertain worker stranded the rest of the vessel: $output"
  [ -f "$world/primary" ] && [ "$(< "$world/launches")" = later ] || fail 'recovery did not isolate the uncertain worker'
  jq -e '.body.phase == "complete" and .body.tasks.dirty.attention' "$FM_STATE_OVERRIDE/.vessel-recovery.json" >/dev/null || fail 'uncertainty was not retained'
  assert_contains "$(< "$FM_STATE_OVERRIDE/.wake-queue")" 'dirty' 'primary was not told about the uncertain worker'
  bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" >/dev/null || fail 'repeated recovery failed'
  [ "$(< "$world/launches")" = later ] || fail 'retry duplicated an uncertain worker'
  pass 'an uncertain worker stays untouched while unrelated workers and the primary recover'
)

completed_stop_proof_reaches_control() (
  local world="$TMP_ROOT/stop-proof" output
  local recovery_server recovery_replacement recovery_pane recovery_socket recovery_cli
  recovery_fixture "$world"
  bash "$recovery_cli" allstop --anchor "$FM_ANCHOR" >/dev/null || fail 'initial allstop failed'
  bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" >/dev/null || fail 'initial aheadfull failed'
  # Exercise the real control/spawn absence gate, not the lifecycle fixture.
  output=$(bash -c '
    . "$1/bin/fm-backend.sh"
    . "$1/bin/fm-control-lib.sh"
    fm_control_endpoint_absence_verdict tmux firstmate:fm-parked "$FM_STATE_OVERRIDE/parked.meta"
  ' bash "$ROOT") || fail 'control absence gate failed'
  [ "$output" = $'gone\t' ] || fail "completed allstop proof did not reach ordinary restart: $output"
  pass 'completed allstop proof remains usable by ordinary control for a parked worker'
)

allstop_resume_replays_owned_work_once() (
  local world="$TMP_ROOT/fr" output receipt
  local recovery_server recovery_replacement recovery_pane recovery_socket recovery_cli
  recovery_fixture "$world"
  receipt="$FM_STATE_OVERRIDE/.vessel-recovery.json"
  bash "$recovery_cli" allstop --anchor "$FM_ANCHOR" > "$world/stop" || fail 'allstop did not verify shutdown'
  [ ! -S "$recovery_socket" ] && [ ! -e "$world/validation-running" ] || fail 'allstop left original services running'
  touch "$world/active-pipeline-record"
  output=$(bash "$recovery_cli" allstop --anchor "$FM_ANCHOR" 2>&1) || fail "repeat allstop with daemon already down: $output"
  [ -f "$world/active-pipeline-record" ] || fail 'allstop removed the active pipeline record'
  cp "$receipt" "$world/receipt"
  printf 'corrupt\n' > "$receipt"
  if output=$(bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" --if-pending -- touch "$world/forbidden" 2>&1); then fail 'corrupt receipt allowed launch'; fi
  assert_contains "$output" 'corrupt allstop receipt' 'corrupt receipt diagnostic'
  [ ! -e "$world/forbidden" ] || fail 'launch executed after failed recovery'
  cp "$world/receipt" "$receipt"
  mv "$TREEHOUSE_ROOT/dirty" "$TREEHOUSE_ROOT/missing"
  if output=$(bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" 2>&1); then fail 'missing directory allowed resume'; fi
  assert_contains "$output" 'isolated vessel worktree is missing' 'missing directory diagnostic'
  mv "$TREEHOUSE_ROOT/missing" "$TREEHOUSE_ROOT/dirty"
  cp "$FM_STATE_OVERRIDE/dirty.meta" "$world/dirty.meta"
  printf 'home=/outside\n' >> "$FM_STATE_OVERRIDE/dirty.meta"
  if output=$(bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" 2>&1); then fail 'foreign-home record allowed resume'; fi
  assert_contains "$output" 'not a local vessel worker' 'foreign-home diagnostic'
  cp "$world/dirty.meta" "$FM_STATE_OVERRIDE/dirty.meta"
  recovery_bind_socket
  jq --argjson pid "$recovery_replacement" '.pid = $pid' "$world/tmux.json" > "$world/changed"
  mv "$world/changed" "$world/tmux.json"
  if output=$(bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" 2>&1); then fail 'foreign socket allowed resume'; fi
  assert_contains "$output" 'socket path reused' 'reused socket diagnostic'
  rm "$recovery_socket"
  touch "$world/fail-window" "$world/fail-launch" "$world/block-launch"
  if bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" > "$world/interrupted" 2>&1; then fail 'interrupted empty endpoint publication succeeded'; fi
  [ ! -e "$world/launches" ] || fail 'worker launched at an unacknowledged endpoint'
  bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" > "$world/lost-launch" 2>&1 & local resuming=$!
  for _ in $(seq 1 200); do [ ! -e "$world/blocked" ] || break; sleep 0.05; done
  [ -e "$world/blocked" ] || fail "resume did not reach launch: $(< "$world/lost-launch")"
  if output=$(bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" 2>&1); then fail 'concurrent resume acquired the lock'; fi
  assert_contains "$output" 'another anchor operation' 'concurrent resume conflict diagnostic'
  rm "$world/block-launch"
  if wait "$resuming"; then fail 'interrupted replacement publication succeeded'; fi
  bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" --if-pending -- touch "$world/primary" > "$world/final" 2>&1 || fail "resume did not adopt the published worker: $(< "$world/final")"
  [ -f "$world/primary" ] || fail 'launch did not run after successful recovery'
  bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" || fail 'repeated resume failed'
  [ "$(< "$world/launches")" = dirty ] && [ "$(< "$world/starts")" = validation ] || fail 'resume duplicated launch or restarted validation twice'
  [ "$(< "$TREEHOUSE_ROOT/dirty/file")" = 'unsaved edits' ] || fail 'resume discarded dirty work'
  [ "$(< "$FM_STATE_OVERRIDE/parked.status")" = 'captain decision pending at https://example.invalid/pull/7' ] || fail 'resume changed validation decision custody'
  assert_contains "$(< "$world/final")" 'worker began processing its recovered instructions' 'resume must wait for native turn proof'
  pass 'allstop migrates live legacy records; interrupted publication and concurrent resume launch one worker and preserve parked work'
)

launch_recovers_after_reboot() (
  local world="$TMP_ROOT/reboot-launch" output boot blocker rc=0
  local recovery_server recovery_replacement recovery_pane recovery_socket recovery_cli
  recovery_fixture "$world"
  boot=0a000000-0000-0000-0000-000000000000
  # A terminal recorded before this boot must not be mistaken for a current process.
  printf 'tmux_worker_terminal=%s:1:%s:1\n' "$boot" "$recovery_pane" >> "$FM_STATE_OVERRIDE/dirty.meta"
  bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" --if-pending -- touch "$world/live" || fail 'live launch failed'
  [ -f "$world/live" ] && [ ! -e "$world/launches" ] || fail 'launch disturbed a reachable server'
  kill "$recovery_server"
  wait "$recovery_server" 2>/dev/null || true
  rm "$recovery_socket" "$world/validation-running"
  jq '.panes = {}' "$world/tmux.json" > "$world/next.json"
  mv "$world/next.json" "$world/tmux.json"
  bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" --if-pending -- true || fail 'same-boot launch failed'
  [ ! -e "$world/launches" ] || fail 'socket absence alone triggered recovery'
  printf '%s\n' "$boot" > "$FM_STATE_OVERRIDE/.vessel-boot"
  printf '%s\n' "$recovery_pane" > "$FM_STATE_OVERRIDE/.lock"
  env -i FM_HOME="$FM_HOME" "$(command -v sleep)" 10 & blocker=$!
  bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" --if-pending -- touch "$world/primary" > "$world/blocked" 2>&1 || rc=$?
  kill "$blocker" 2>/dev/null || true
  wait "$blocker" 2>/dev/null || true
  [ "$rc" != 0 ] && [ ! -e "$world/primary" ] && [ ! -e "$world/launches" ] || fail 'reboot recovery ignored a live vessel process'
  assert_contains "$(< "$world/blocked")" 'vessel processes are still running' 'live process diagnostic'
  touch "$world/fail-launch"
  if bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" --if-pending -- touch "$world/primary" > "$world/interrupted" 2>&1; then fail 'interrupted relaunch succeeded'; fi
  [ ! -e "$world/primary" ] || fail 'interrupted relaunch opened Pi'
  assert_grep 'control_relaunch_tx=' "$FM_STATE_OVERRIDE/dirty.meta" 'reboot recovery must publish despite a reused lock PID'
  [ ! -e "$FM_STATE_OVERRIDE/.lock" ] || fail 'reboot recovery retained a primary PID from the old boot'
  output=$(bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" --if-pending -- touch "$world/primary" 2>&1) || fail "reboot launch did not finish recovery before opening Pi: $output"
  [ -f "$world/primary" ] && [ "$(< "$world/launches")" = dirty ] || fail 'reboot launch skipped the active worker or relaunched parked work'
  bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" --if-pending -- true || fail 'repeat launch failed'
  [ "$(< "$world/launches")" = dirty ] || fail 'repeat launch duplicated the worker'
  [ "$(< "$TREEHOUSE_ROOT/dirty/file")" = 'unsaved edits' ] || fail 'reboot launch discarded dirty work'
  pass 'launch detects a reboot and recovers before opening Pi without disturbing reachable workers'
)

allstop_recovers_without_the_original_server() (
  local mode world output receipt blocker stop_rc resume_rc terminal launches=dirty starts=validation old_boot=0a000000-0000-0000-0000-000000000000
  local recovery_server recovery_replacement recovery_pane recovery_socket recovery_cli
  for mode in legacy interrupted uncommitted reboot resuming complete; do (
    world="$TMP_ROOT/cold-$mode"
    recovery_fixture "$world"
    receipt="$FM_STATE_OVERRIDE/.vessel-recovery.json"
    case "$mode" in
      interrupted|reboot)
        touch "$world/refuse-stop"
        if bash "$recovery_cli" allstop --anchor "$FM_ANCHOR" > "$world/stop" 2>&1; then fail 'unconfirmed worker stop succeeded'; fi
        ;;
      uncommitted)
        bash "$recovery_cli" allstop --anchor "$FM_ANCHOR" >/dev/null || fail 'initial allstop failed'
        recovery_bind_socket
        ;;
      resuming|complete)
        if [ "$mode" = resuming ]; then
          recovery_interrupt_after_publication "$world"
          mv "$recovery_socket" "$recovery_socket.offline"
          if output=$(bash "$recovery_cli" allstop --anchor "$FM_ANCHOR" 2>&1); then fail 'detached replacement server was mistaken for a dead server'; fi
          assert_contains "$output" 'still running' 'detached replacement server diagnostic'
          mv "$recovery_socket.offline" "$recovery_socket"
        else
          bash "$recovery_cli" allstop --anchor "$FM_ANCHOR" >/dev/null || fail 'initial allstop failed'
          bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" >/dev/null || fail 'initial aheadfull failed'
        fi
        recovery_server=$recovery_replacement
        env -i "$(command -v sleep)" 120 & recovery_replacement=$!
        jq --argjson pid "$recovery_replacement" '.replacement_pid = $pid' "$world/tmux.json" > "$world/next.json"
        mv "$world/next.json" "$world/tmux.json"
        launches=$'dirty\ndirty' starts=$'validation\nvalidation'
        ;;
    esac
    case "$mode" in
      reboot|uncommitted)
        python3 - "$receipt" "$mode" "$old_boot" <<'PY'
import hashlib, json, sys
from pathlib import Path
path = Path(sys.argv[1])
receipt = json.loads(path.read_text())
body = receipt['body']
if sys.argv[2] == 'reboot':
    # A prior boot's PID/start pair happens to match a live process now.
    body['server'][0] = sys.argv[3]
else:
    # All worker stops were acknowledged, but the shutdown wasn't committed.
    body['shutdown'] = False
receipt['sha256'] = hashlib.sha256(json.dumps(body, sort_keys=True).encode()).hexdigest()
path.write_text(json.dumps(receipt))
PY
        if [ "$mode" = reboot ]; then
          printf 'tmux_worker_terminal=%s:1:%s:1\n' "$old_boot" "$recovery_pane" >> "$FM_STATE_OVERRIDE/dirty.meta"
        fi
        ;;
      *)
        kill "$recovery_server"
        wait "$recovery_server" 2>/dev/null || true
        ;;
    esac
    if [ "$mode" = reboot ] || [ "$mode" = complete ]; then
      touch "$world/stale-socket"
    else
      rm "$recovery_socket"
    fi
    rm -f "$world/validation-running"
    jq '.panes = {}' "$world/tmux.json" > "$world/next.json"
    mv "$world/next.json" "$world/tmux.json"
    if [ "$mode" = legacy ]; then
      env -i FM_HOME="$FM_HOME" "$(command -v sleep)" 10 & blocker=$!
      stop_rc=0 resume_rc=0
      bash "$recovery_cli" allstop --anchor "$FM_ANCHOR" > "$world/blocked-stop" 2>&1 || stop_rc=$?
      bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" > "$world/blocked-resume" 2>&1 || resume_rc=$?
      kill "$blocker" 2>/dev/null || true
      wait "$blocker" 2>/dev/null || true
      [ "$stop_rc" != 0 ] && [ "$resume_rc" != 0 ] || fail 'cold recovery credited a stop with a live vessel process'
      assert_contains "$(< "$world/blocked-stop")" 'shutdown incomplete' 'live vessel process diagnostic'
      assert_contains "$(< "$world/blocked-resume")" 'retry allstop before aheadfull' 'incomplete cold stop diagnostic'

      env -i "$(command -v setsid)" "$(command -v sleep)" 10 & blocker=$!
      for _ in $(seq 1 20); do
        terminal=$(python3 "$world/core/bin/fm-tmux-worker.py" record "$blocker" 2>/dev/null) && break
        sleep 0.05
      done
      [ -n "$terminal" ] || fail 'fixture did not create a terminal session'
      printf 'tmux_worker_terminal=%s\n' "$terminal" >> "$FM_STATE_OVERRIDE/dirty.meta"
      stop_rc=0
      bash "$recovery_cli" allstop --anchor "$FM_ANCHOR" > "$world/blocked-terminal" 2>&1 || stop_rc=$?
      kill "$blocker" 2>/dev/null || true
      wait "$blocker" 2>/dev/null || true
      [ "$stop_rc" != 0 ] || fail 'cold allstop ignored a live recorded terminal'
      assert_contains "$(< "$world/blocked-terminal")" 'cannot verify the recorded worker terminal is gone' 'live terminal diagnostic'
    fi
    output=$(bash "$recovery_cli" allstop --anchor "$FM_ANCHOR" 2>&1) || fail "cold allstop ($mode): $output"
    jq -e '.body.shutdown and .body.tasks.dirty.outcome == "stopped" and .body.tasks.parked.outcome == "parked"' "$receipt" >/dev/null || fail 'cold allstop did not publish stopped and parked outcomes'
    bash "$recovery_cli" allstop --anchor "$FM_ANCHOR" >/dev/null || fail 'cold allstop was not repeatable'
    case "$mode" in
      resuming|complete) [ "$(< "$world/launches")" = dirty ] || fail 'allstop duplicated a launch' ;;
      *) [ ! -e "$world/launches" ] || fail 'allstop launched a worker' ;;
    esac
    bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" >/dev/null || fail "cold aheadfull ($mode) failed"
    bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" >/dev/null || fail 'repeated aheadfull failed'
    [ "$(< "$world/launches")" = "$launches" ] || fail 'cold recovery lost or duplicated the active worker or relaunched parked work'
    [ "$(< "$TREEHOUSE_ROOT/dirty/file")" = 'unsaved edits' ] || fail 'cold recovery discarded dirty work'
    case "$mode" in
      legacy) [ ! -e "$world/starts" ] || fail 'legacy cold recovery started an unrecorded daemon' ;;
      *) [ "$(< "$world/starts")" = "$starts" ] || fail 'cold recovery forgot or duplicated validation startup' ;;
    esac
  ); done
  pass 'allstop reconciles absent and stale tmux after legacy shutdown, reboot, or interrupted and completed recovery'
)

interrupted_allstop_retains_the_original_worker() (
  local world="$TMP_ROOT/is" output
  local recovery_server recovery_replacement recovery_pane recovery_socket recovery_cli
  recovery_fixture "$world"
  touch "$world/refuse-stop"
  if bash "$recovery_cli" allstop --anchor "$FM_ANCHOR" > "$world/stop" 2>&1; then fail 'unconfirmed worker stop succeeded'; fi
  [ -S "$recovery_socket" ] || fail 'unverified stop destroyed the original server'
  mv "$recovery_socket" "$recovery_socket.offline"
  if output=$(bash "$recovery_cli" allstop --anchor "$FM_ANCHOR" 2>&1); then fail 'missing socket was mistaken for a dead original server'; fi
  assert_contains "$output" 'original tmux server unavailable but still running' 'live original server diagnostic'
  if output=$(bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" 2>&1); then fail 'unavailable live original server allowed resume'; fi
  assert_contains "$output" 'original tmux server unavailable' 'missing original socket diagnostic'
  mv "$recovery_socket.offline" "$recovery_socket"
  bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" > "$world/resume" 2>&1 || fail "interrupted stop could not resume: $(< "$world/resume")"
  assert_contains "$(< "$world/resume")" 'left the original live worker intact' 'resume must adopt the original process'
  [ ! -e "$world/launches" ] || fail 'interrupted allstop duplicated an original worker'
  pass 'interrupted allstop refuses an unavailable live server and adopts its original workers on reconnect'
)

stopped_vessel_refuses_scout_promotion() (
  local world="$TMP_ROOT/promotion" output rc=0
  local recovery_server recovery_replacement recovery_pane recovery_socket recovery_cli
  recovery_fixture "$world"
  printf 'kind=scout\n' > "$world/scout"
  rg -v '^kind=' "$FM_STATE_OVERRIDE/dirty.meta" >> "$world/scout"
  cp "$world/scout" "$FM_STATE_OVERRIDE/dirty.meta"
  printf '# Task\n## Captain\x27s intent\nPreserve the existing work.\n\n## Firstmate spec\nStop and recover this worker.\n' > "$FM_DATA_OVERRIDE/dirty/brief.md"
  cp "$FM_DATA_OVERRIDE/dirty/brief.md" "$world/brief"
  bash "$recovery_cli" allstop --anchor "$FM_ANCHOR" > "$world/stop" || fail 'allstop did not checkpoint the scout'
  output=$(flock -x -n -E 75 --close "$FM_HOME.lock" env FM_ROOT_OVERRIDE="$ROOT" \
    "$ROOT/bin/fm-promote.sh" dirty --mode local-only --yolo off 2>&1) || rc=$?
  [ "$rc" = 75 ] || fail "promotion did not honor an exclusive vessel lock (exit $rc): $output"
  if output=$(FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-promote.sh" dirty --mode local-only --yolo off 2>&1); then
    fail 'promotion changed an already stopped vessel'
  fi
  assert_contains "$output" 'vessel recovery is pending' 'promotion must refuse pending recovery without changes'
  cmp "$world/scout" "$FM_STATE_OVERRIDE/dirty.meta" || fail 'refused promotion changed the task record'
  cmp "$world/brief" "$FM_DATA_OVERRIDE/dirty/brief.md" || fail 'refused promotion changed the instructions'
  bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" || fail 'refused promotion stranded a verified stop'
  [ "$(< "$world/launches")" = dirty ] || fail 'scout was not recovered exactly once'
  pass 'scout promotion cannot change recovery-owned records during or after allstop'
)

stopped_vessel_refuses_review_resume_without_writes() (
  local world="$TMP_ROOT/review-resume" output rc=0
  local recovery_server recovery_replacement recovery_pane recovery_socket recovery_cli
  recovery_fixture "$world"
  printf 'pr=https://example.invalid/pull/7\nhead=abc\nparked_at=1\n' > "$FM_STATE_OVERRIDE/parked.review-park"
  cp "$FM_STATE_OVERRIDE/parked.review-park" "$world/parked"
  cp "$FM_STATE_OVERRIDE/parked.status" "$world/status"
  bash "$recovery_cli" allstop --anchor "$FM_ANCHOR" > "$world/stop" || fail 'allstop did not checkpoint the parked worker'
  output=$(flock -x -n -E 75 --close "$FM_HOME.lock" "$ROOT/bin/fm-park.sh" resume parked --trigger 'review arrived' 2>&1) || rc=$?
  [ "$rc" = 75 ] || fail "review resume did not honor an exclusive vessel lock (exit $rc): $output"
  if output=$("$ROOT/bin/fm-park.sh" resume parked --trigger 'review arrived' 2>&1); then
    fail 'review resume proceeded while vessel recovery owned the worker'
  fi
  assert_contains "$output" 'vessel recovery is pending' 'review resume must refuse before writing a working event'
  cmp "$world/parked" "$FM_STATE_OVERRIDE/parked.review-park" || fail 'refused review resume changed the park record'
  cmp "$world/status" "$FM_STATE_OVERRIDE/parked.status" || fail 'refused review resume published a status'
  bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" || fail 'refused review resume stranded vessel recovery'
  [ "$(< "$world/launches")" = dirty ] || fail 'worker parked on review was relaunched'
  pass 'review resume cannot change parking records while allstop owns them'
)

resume_recreates_recorded_tmux_sessions() (
  local world="$TMP_ROOT/session-replay" output
  local recovery_server recovery_replacement recovery_pane recovery_socket recovery_cli
  recovery_fixture "$world" custom
  recovery_add_task "$world" other firstmate
  recovery_add_task "$world" same custom
  bash "$recovery_cli" allstop --anchor "$FM_ANCHOR" > "$world/stop" || fail 'alternate-session allstop did not verify shutdown'
  rmdir "${recovery_socket%/*}" "$TMUX_TMPDIR"
  touch "$world/fail-window"
  if output=$(bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" 2>&1); then fail 'interrupted window creation succeeded'; fi
  assert_contains "$output" 'fixture lost window publication acknowledgement' "resume did not reach named window creation: $output"
  [ ! -e "$world/launches" ] || fail 'interrupted window creation launched a worker'
  output=$(bash "$recovery_cli" open --anchor "$FM_ANCHOR" --agent pi -- \
    bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" --if-pending -- touch "$world/primary" 2>&1) \
    || fail "named sessions blocked launch: $output"
  jq -e '(.sessions | sort) == ["custom","firstmate"] and (.panes | keys == ["custom:fm-dirty","custom:fm-same","firstmate:fm-other"])' \
    "$world/tmux.json" >/dev/null || fail 'recovery did not recreate the exact sessions and windows'
  [ -f "$world/primary" ] && [ "$(< "$world/launches")" = $'dirty\nother\nsame' ] || fail 'workers did not resume exactly once in their original sessions'
  pass 'allstop and resume round-trip workers across multiple recorded tmux sessions'
)

arrival_resumes_workers_with_no_tmux_socket_directory() (
  setup_harbors resume-arrival
  local world="$FM_FIXTURE_WORLD/recovery" output socket_dir
  local recovery_server recovery_replacement recovery_pane recovery_socket recovery_cli
  recovery_fixture "$world" firstmate "$FM_ANCHOR"
  rm "$FM_FIXTURE_WORLD/hosts/desktop/home/.local/share/firstmate"
  ln -s "$world/core" "$FM_FIXTURE_WORLD/hosts/desktop/home/.local/share/firstmate"
  activate_harbor laptop
  bash "$ANCHOR_CLI" sail --anchor "$FM_ANCHOR" --from desktop >/dev/null || fail 'could not transfer the stopped workers'
  socket_dir="${recovery_socket%/*}"
  [ -d "$TMUX_TMPDIR" ] && [ ! -e "$socket_dir" ] || fail 'arrival must have no per-user tmux directory'
  mkdir "$world/outside"
  ln -s "$world/outside" "$socket_dir"
  if output=$(bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" 2>&1); then fail 'resume followed a socket directory symlink'; fi
  assert_contains "$output" 'unsafe tmux socket directory' 'expected refusal before writing outside the vessel'
  [ ! -e "$world/outside/default" ] && [ ! -e "$world/launches" ] || fail 'unsafe directory allowed a server or worker to start'
  rm "$socket_dir"

  output=$(bash "$recovery_cli" open --anchor "$FM_ANCHOR" --agent pi -- \
    bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" --if-pending -- touch "$world/primary" 2>&1) \
    || fail "launch could not recover workers on arrival: $output"
  [ -f "$world/primary" ] && [ -S "$recovery_socket" ] || fail 'launch did not bring up tmux and open the primary'
  [ "$(stat -c %a "$socket_dir")" = 700 ] || fail 'recreated tmux directory is not private'
  bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" || fail 'repeated resume failed'
  [ "$(< "$world/launches")" = dirty ] || fail 'arrival duplicated the active worker or relaunched a parked worker'
  [ "$(< "$TREEHOUSE_ROOT/dirty/file")" = 'unsaved edits' ] || fail 'arrival lost uncommitted changes'
  pass 'launch after sailing recreates the private tmux directory and recovers the original unparked worker once'
)

recovery_interrupt_after_publication() {
  local world=$1 output
  bash "$recovery_cli" allstop --anchor "$FM_ANCHOR" > "$world/stop" || fail 'initial allstop did not verify shutdown'
  touch "$world/fail-launch"
  if output=$(bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" 2>&1); then fail 'the lost launch acknowledgement fixture did not interrupt resume'; fi
  assert_grep 'control_relaunch_tx=' "$FM_STATE_OVERRIDE/dirty.meta" 'injected crash should come after publication'
  [ "$(< "$world/launches")" = dirty ] || fail 'the first replacement was not published'
}

recovery_set_dirty_pane_state() {
  local world=$1 state=$2
  jq --arg state "$state" '.panes["firstmate:fm-dirty"].state = $state' "$world/tmux.json" > "$world/next.json"
  mv "$world/next.json" "$world/tmux.json"
}

dead_published_worker_can_resume_in_place() (
  local world="$TMP_ROOT/replace-dead" output
  local recovery_server recovery_replacement recovery_pane recovery_socket recovery_cli
  recovery_fixture "$world"
  recovery_interrupt_after_publication "$world"
  recovery_set_dirty_pane_state "$world" ambiguous
  output=$(bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" 2>&1) || fail 'one ambiguous replacement blocked its supervisor'
  jq -e '.body.tasks.dirty.attention' "$FM_STATE_OVERRIDE/.vessel-recovery.json" >/dev/null || fail 'uncertainty was not retained'
  assert_contains "$output" 'reads ambiguous' 'retry must require a positively stopped replacement'
  [ "$(< "$world/launches")" = dirty ] || fail 'ambiguous recovery duplicated the worker'

  recovery_set_dirty_pane_state "$world" dead
  touch "$world/ambiguous-before-publication"
  output=$(bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" --if-pending -- touch "$world/primary" 2>&1) || fail 'an uncertain retry blocked the primary'
  assert_contains "$output" 'fixture interrupted before publishing the replacement' "resume did not retry the proven-dead worker: $output"
  [ -e "$world/primary" ] && [ "$(< "$world/launches")" = dirty ] || fail 'an ambiguous failed retry was credited as a new worker'
  assert_contains "$(< "$FM_STATE_OVERRIDE/.wake-queue")" 'recovery needs reconciliation' 'the primary did not receive the uncertain recovery'
  assert_no_grep 'left stopped' "$FM_STATE_OVERRIDE/.wake-queue" 'uncertainty was misreported as stopped'
  recovery_set_dirty_pane_state "$world" dead
  output=$(bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" --if-pending -- touch "$world/primary" 2>&1) \
    || fail "a proven-dead replacement blocked launch: $output"
  bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" || fail 'repeated resume after retry failed'
  [ -f "$world/primary" ] && [ "$(< "$world/launches")" = $'dirty\ndirty' ] || fail 'launch did not replace exactly one stopped worker'
  [ "$(< "$world/starts")" = validation ] && [ "$(< "$TREEHOUSE_ROOT/dirty/file")" = 'unsaved edits' ] \
    || fail 'retry duplicated daemon startup or changed work'
  pass 'resume retries a positively stopped replacement without accepting old launch proof, duplicating validation or disturbing work'
)

replacement_now_waiting_stays_parked() (
  local world="$TMP_ROOT/replace-waiting" output
  local recovery_server recovery_replacement recovery_pane recovery_socket recovery_cli
  recovery_fixture "$world"
  recovery_interrupt_after_publication "$world"
  touch "$world/dirty-now-waiting"
  recovery_set_dirty_pane_state "$world" dead
  output=$(bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" --if-pending -- touch "$world/primary" 2>&1) \
    || fail "a replacement with new validation ownership blocked launch: $output"
  [ -f "$world/primary" ] && [ "$(< "$world/launches")" = dirty ] || fail 'resume relaunched a worker now held by validation'
  python3 "$ROOT/bin/fm-vessel.py" _worker-stopped --anchor "$FM_ANCHOR" --task-record "$FM_STATE_OVERRIDE/dirty.meta" || fail 'the stopped replacement retained a published transaction instead of usable stop evidence'
  pass 'a worker now awaiting validation stays parked on retry after its published replacement exits'
)

completed_backlog_refusal_does_not_block_launch() (
  local world="$TMP_ROOT/skip-done" output
  local recovery_server recovery_replacement recovery_pane recovery_socket recovery_cli
  recovery_fixture "$world"
  recovery_add_task "$world" later firstmate
  bash "$recovery_cli" allstop --anchor "$FM_ANCHOR" > "$world/stop" || fail 'initial allstop did not verify shutdown'
  touch "$world/dirty-backlog-done"
  output=$(bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" --if-pending -- touch "$world/primary" 2>&1) \
    || fail "a stopped worker with a completed backlog item blocked launch: $output"
  [ -f "$world/primary" ] && [ "$(< "$world/launches")" = later ] || fail 'recovery did not open the primary and start the later worker'
  assert_contains "$output" 'dirty: could not restart (its backlog item is already done)' 'recovery did not explain the worker was skipped'
  assert_contains "$output" 'left stopped; firstmate has been told' 'recovery did not say what happens to the stopped worker'
  jq -e '.panes["firstmate:fm-dirty"].state == "dead"' "$world/tmux.json" >/dev/null || fail 'deferred worker is not stopped'
  [ "$(< "$TREEHOUSE_ROOT/dirty/file")" = 'unsaved edits' ] || fail 'recovery discarded local work'
  assert_contains "$(< "$FM_STATE_OVERRIDE/.wake-queue")" 'check: vessel recovery: dirty could not be restarted' 'primary was not notified about the deferred worker'
  bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" || fail 'repeated resume failed'
  [ "$(wc -l < "$FM_STATE_OVERRIDE/.wake-queue")" -eq 1 ] && [ "$(< "$world/launches")" = later ] \
    || fail 'repeated resume duplicated a notification or a worker'
  pass 'a completed backlog item cannot block recovery of later workers or the primary'
)

interrupted_resume_can_allstop_again() (
  local world="$TMP_ROOT/restop" output new_server orphan terminal rc=0
  local recovery_server recovery_replacement recovery_pane recovery_socket recovery_cli
  recovery_fixture "$world"
  recovery_add_task "$world" later firstmate
  recovery_interrupt_after_publication "$world"
  recovery_set_dirty_pane_state "$world" dead
  env -i "$(command -v setsid)" /bin/sleep 60 & orphan=$!
  for _ in $(seq 1 50); do
    terminal=$(python3 "$ROOT/bin/fm-tmux-worker.py" record "$orphan" 2>/dev/null) && break
    sleep .02
  done
  [ -n "$terminal" ] || fail 'replacement terminal fixture did not start'
  printf 'tmux_worker_terminal=%s\n' "$terminal" >> "$FM_STATE_OVERRIDE/dirty.meta"
  cp "$world/tmux.json" "$world/known.json"
  jq 'del(.panes["firstmate:fm-dirty"])' "$world/known.json" > "$world/tmux.json"
  if output=$(bash "$recovery_cli" allstop --anchor "$FM_ANCHOR" 2>&1); then
    kill "$orphan"; fail 'allstop discarded proof for a missing published worker'
  fi
  kill "$orphan"; wait "$orphan" 2>/dev/null || true
  assert_contains "$output" 'no verified stop receipt' "a missing replacement does not prove its worker stopped: $output"
  [ -S "$recovery_socket" ] || fail 'unverified stop removed the server'
  mv "$world/known.json" "$world/tmux.json"
  output=$(bash "$recovery_cli" allstop --anchor "$FM_ANCHOR" 2>&1) || fail "allstop could not reconcile partial recovery: $output"
  [ ! -S "$recovery_socket" ] && [ ! -e "$world/validation-running" ] || fail 'allstop left recovery services running'
  [ "$(< "$world/launches")" = dirty ] || fail 'allstop launched a worker'
  # The second stop used the fixture's replacement PID. Start a fresh PID for the next server.
  env -i "$(command -v sleep)" 120 & new_server=$!
  jq --argjson pid "$new_server" '.replacement_pid = $pid' "$world/tmux.json" > "$world/next.json"
  mv "$world/next.json" "$world/tmux.json"
  output=$(bash "$recovery_cli" aheadfull --anchor "$FM_ANCHOR" 2>&1) || rc=$?
  kill "$new_server" 2>/dev/null || true
  wait "$new_server" 2>/dev/null || true
  [ "$rc" = 0 ] || fail "workers did not resume after a second verified stop: $output"
  [ "$(< "$world/launches")" = $'dirty\ndirty\nlater' ] || fail 'allstop dropped a worker that had not yet been relaunched'
  [ "$(< "$TREEHOUSE_ROOT/dirty/file")" = 'unsaved edits' ] || fail 'second shutdown changed dirty work'
  pass 'allstop can reconcile interrupted resume without forgetting workers that had not restarted yet'
)

if [ -n "${FM_TEST_ONLY:-}" ]; then
  "$FM_TEST_ONLY"
  exit
fi

fm_test_run incomplete_stop_cannot_admit_new_writers completed_retry_does_not_restore_obsolete_fleet_constraints original_server_adopts_its_recovery_window_after_a_crash stop_proof_is_bound_to_the_worker_generation disappearing_pane_can_finish_allstop disappearing_legacy_pane_can_finish_allstop waiting_disposition_is_rechecked stale_deferred_receipt_cannot_target_a_new_worker interactive_retry_uses_the_same_recovery_protocol harness_without_native_events_does_not_wait_forever uncertain_worker_does_not_strand_others completed_stop_proof_reaches_control launch_recovers_after_reboot allstop_recovers_without_the_original_server completed_backlog_refusal_does_not_block_launch arrival_resumes_workers_with_no_tmux_socket_directory sailing_reuses_verified_allstop pushing_reuses_empty_allstop dead_published_worker_can_resume_in_place replacement_now_waiting_stays_parked interrupted_resume_can_allstop_again resume_recreates_recorded_tmux_sessions stopped_vessel_refuses_scout_promotion stopped_vessel_refuses_review_resume_without_writes stale_tmux_socket_does_not_block_recovery legacy_stop_without_evidence_refuses allstop_resume_replays_owned_work_once interrupted_allstop_retains_the_original_worker host_xdg_paths_are_preserved shell_startup_does_not_poison_sailing interrupted_copy_can_retry_without_cleanup legacy_cache_records_remain_usable interrupted_initialization_resumes projects_use_main_then_master_or_skip sailing_can_cancel_without_losing_work source_stop_refusal_can_cancel_before_registration cancellation_revokes_delayed_activation opening_offers_sailing_recovery opening_initializes_and_preserves_runtime_arguments opening_refusals_do_not_launch_or_adopt_state opening_sails_new_and_registered_vessels interactive_scuttling_requires_exact_confirmation named_vessels_are_independent vessel_names_and_layout_are_validated named_vessels_sail_independently vessel_project_failures_block_launch_and_can_retry vessel_projects_clone_origins_only_when_missing scuttling_waits_for_requested_primary_cleanup scuttling_requires_confirmation_and_preserves_outside_files scuttling_refuses_live_work_and_its_own_primary scuttling_a_cache_does_not_touch_other_harbors replaced_anchor_locks_are_rejected pushing_anchors_the_destination_without_reverse_ssh pushing_retries_copy_and_activation_failures pushing_lost_activation_ack_never_overwrites_active_work pushing_rejects_conflicts_and_its_own_primary pushing_unknown_work_refuses_without_killing_it sailing_stops_registered_work_without_discarding_state unavailable_sources_report_the_payload_reason source_stop_errors_preserve_the_refusal_reason unknown_source_work_blocks_copy_without_killing_it inactive_cache_is_not_an_authoritative_source harbor_names_are_lowercase_and_unique pending_arrival_never_exports_its_cache sailing_does_not_confuse_ssh_aliases_with_multiple_holders sailing_copies_and_redirects_origin sailing_follows_hints_and_syncs_inactive_cache failed_copy_can_retry_without_launching lost_origin_ack_does_not_activate_destination sailing_falls_back_when_last_known_is_unreachable sailing_never_adopts_an_unrelated_vessel sailing_refuses_conflicting_anchored_copies sailing_refuses_source_changes_before_copy core_environment_composes_forwarding_layers unanchored_launch_is_refused local_anchor_records_options_and_preserves_argv boarding_gate_never_repairs_metadata options_and_unregistered_work_are_preserved anchor_operations_use_one_regular_lock raising_anchor_prompts_without_moving_or_deleting_work sailing_confirms_remote_process_shutdown_before_copying stale_process_approvals_never_signal_a_new_identity
