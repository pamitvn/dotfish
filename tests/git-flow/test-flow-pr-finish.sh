#!/usr/bin/env bash
# Fixture tests for the PR finish path (flow hotfix|release finish): no rebase when the base is already in the branch, rebase guard, rebase otherwise.
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONF=${FLOW_CONF:-$HERE/../../config/fish/conf.d/75-git-flow.fish}
FN=${FLOW_FN:-$HERE/../../config/fish/functions/flow.fish}

export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

PASS=0
FAIL=0
FAILED=""
B=hotfix/TRUST-1-demo

ok() {
  if [ "$2" = "$3" ]; then
    PASS=$((PASS + 1)); echo "PASS $1"
  else
    FAIL=$((FAIL + 1)); FAILED="$FAILED $1"
    echo "FAIL $1: got '$2', want '$3'"
    sed 's/^/    | /' <<<"$OUT"
  fi
}

setup() {
  T=$(mktemp -d)
  T=$(cd "$T" && pwd -P)
  git init -q --bare "$T/origin.git"
  git init -q -b main "$T/r"
  R="$T/r"
  git -C "$R" remote add origin "$T/origin.git"
  git -C "$R" config gitflow.branch.develop develop
  git -C "$R" config gitflow.branch.master main
  git -C "$R" config gitflow.prefix.feature TRUST-
  git -C "$R" config gitflow.prefix.hotfix hotfix/
  git -C "$R" config gitflow.prefix.release release/
  commit "init" README.md
  git -C "$R" branch develop
  git -C "$R" push -q origin develop main
  git -C "$R" checkout -q -b "$B"
  LOG="$T/calls"
  : >"$LOG"
  mkdir "$T/bin"
  printf '#!/bin/sh\necho "gh $*" >>"%s"\n' "$LOG" >"$T/bin/gh"
  chmod +x "$T/bin/gh"
}

teardown() { rm -rf "$T"; }

commit() {
  echo "$1" >"$R/$2"
  git -C "$R" add -A && git -C "$R" commit -q -m "$1"
}

# A two-parent merge of unrelated history, as tools/import/sync-repo.sh makes.
sync_merge() {
  git -C "$R" checkout -q --orphan old
  git -C "$R" rm -q -rf .
  commit "old source" old.txt
  git -C "$R" checkout -q "$B"
  git -C "$R" merge -q --no-ff --allow-unrelated-histories -m "sync old" old
}

advance_main() {
  git -C "$R" checkout -q main
  commit "main moves on $1" "main-$1.txt"
  git -C "$R" push -q origin main
  git -C "$R" checkout -q "$B"
}

# finish <preflight exit> <guard: none|pass|refuse> [type] [flags...]
finish() {
  local pre=$1 guard=$2 type=${3:-hotfix}
  shift 3 2>/dev/null || shift $#
  local hooks="function flow_preflight; echo \"preflight \$argv\" >>$LOG; return $pre; end;"
  case $guard in
    pass) hooks+=" function flow_rebase_guard; echo \"guard \$argv\" >>$LOG; end;" ;;
    refuse) hooks+=" function flow_rebase_guard; echo \"guard \$argv\" >>$LOG; echo \"merge \$argv[3] into the branch first, then finish\" >&2; return 1; end;" ;;
  esac
  OUT=$(cd "$R" && PATH="$T/bin:$PATH" fish --no-config -c "source $CONF; source $FN; $hooks flow $type finish $*" 2>&1)
  CODE=$?
}

sha() { git -C "$R" rev-parse "$1"; }
remote_sha() { git -C "$T/origin.git" rev-parse -q --verify "$1" || echo none; }
calls() { tr '\n' '|' <"$LOG"; }
mid_rebase() { test -d "$R/.git/rebase-merge" -o -d "$R/.git/rebase-apply" && echo yes || echo no; }

t_base_in_branch_keeps_merges() {
  setup
  commit "fix one" a.txt
  sync_merge
  commit "fix two" b.txt
  local tip merge main
  tip=$(sha "$B")
  merge=$(sha "$B^")
  main=$(sha main)
  finish 0 refuse
  ok keep_exit "$CODE" 0
  ok keep_branch_untouched "$(sha "$B")" "$tip"
  ok keep_branch_pushed "$(remote_sha "$B")" "$tip"
  ok keep_sync_parent_on_remote "$(git -C "$T/origin.git" merge-base --is-ancestor "$(sha old)" "$B" && echo yes)" yes
  ok keep_merge_on_remote "$(git -C "$T/origin.git" rev-list --merges "$B" | grep -c "$merge")" 1
  ok keep_main_untouched "$(remote_sha main)" "$main"
  ok keep_calls "$(calls)" "preflight hotfix $B|gh pr list --head $B --base main --state open --json url --jq .[0].url // empty|gh pr create --base main --head $B --title $B --fill|gh pr list --head $B --base develop --state open --json url --jq .[0].url // empty|gh pr create --base develop --head $B --title [back-merge] $B --fill|"
  ok keep_says_merge_commit "$(grep -c "Create a merge commit" <<<"$OUT")" 1
  teardown
}

t_base_in_branch_preflight_failure_pushes_nothing() {
  setup
  sync_merge
  finish 1 none
  ok keep_preflight_fail_exit "$CODE" 1
  ok keep_preflight_fail_nothing_pushed "$(remote_sha "$B")" none
  ok keep_preflight_fail_no_pr "$(calls)" "preflight hotfix $B|"
  teardown
}

t_behind_guard_refuses() {
  setup
  sync_merge
  advance_main 1
  local tip
  tip=$(sha "$B")
  finish 0 refuse
  ok refuse_exit "$CODE" 1
  ok refuse_message "$(grep -c "merge origin/main into the branch first, then finish" <<<"$OUT")" 1
  ok refuse_branch_untouched "$(sha "$B")" "$tip"
  ok refuse_nothing_pushed "$(remote_sha "$B")" none
  ok refuse_guard_args_only "$(calls)" "guard hotfix $B origin/main|"
  ok refuse_not_mid_rebase "$(mid_rebase)" no
  teardown
}

t_behind_guard_passes_rebases() {
  setup
  commit "fix one" a.txt
  advance_main 1
  finish 0 pass
  ok rebase_exit "$CODE" 0
  ok rebase_onto_origin_main "$(sha "$B^")" "$(sha origin/main)"
  ok rebase_pushed "$(remote_sha "$B")" "$(sha "$B")"
  ok rebase_guard_then_preflight "$(calls | cut -d'|' -f1-2)" "guard hotfix $B origin/main|preflight hotfix $B"
  ok rebase_says_rebase_and_merge "$(grep -c "Rebase and merge" <<<"$OUT")" 1
  teardown
}

t_behind_no_guard_rebases() {
  setup
  commit "fix one" a.txt
  advance_main 1
  finish 0 none hotfix --no-pr
  ok noguard_exit "$CODE" 0
  ok noguard_onto_origin_main "$(sha "$B^")" "$(sha origin/main)"
  ok noguard_calls "$(calls)" "preflight hotfix $B|"
  teardown
}

t_release_base_in_branch_keeps_merges() {
  setup
  git -C "$R" checkout -q -b release/1.0 main
  B=release/1.0 sync_merge
  local tip
  tip=$(sha release/1.0)
  B=release/1.0 finish 0 refuse release --no-pr
  ok release_exit "$CODE" 0
  ok release_pushed_as_is "$(remote_sha release/1.0)" "$tip"
  ok release_no_guard "$(calls)" "preflight release release/1.0|"
  teardown
}

for t in t_base_in_branch_keeps_merges t_base_in_branch_preflight_failure_pushes_nothing t_behind_guard_refuses \
  t_behind_guard_passes_rebases t_behind_no_guard_rebases t_release_base_in_branch_keeps_merges; do
  "$t"
done
echo "---"
echo "$PASS passed, $FAIL failed${FAILED:+:$FAILED}"
[ "$FAIL" -eq 0 ]
