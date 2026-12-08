#!/usr/bin/env bash
# Only Helm-capable spawns have a generation-private launch directory. A
# leftover pending file identifies a conversation to recover, NOT a live owner.
fm_helm_directory() {  # <state-dir> <task>
  local state=$1 task=$2 gen
  [ -d "$state/$task.task-tmp" ] && [ -f "$state/$task.meta" ] || return 1
  gen=$(awk -F= '$1 == "helm_gen" { print $2; exit }' "$state/$task.meta")
  [[ "$gen" =~ ^s[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  printf '%s/%s.task-tmp/helm.%s' "$state" "$task" "$gen"
}

fm_helm_send_guard() {  # <dir>; FD is held through this caller's delivery
  exec {FM_HELM_SEND_FD}>>"$1/send.lock" && flock -ns "$FM_HELM_SEND_FD" &&
    [ ! -f "$1/pending" ] && { [ ! -f "$1/resume" ] || [ -f "$1/owner" ]; }
}
