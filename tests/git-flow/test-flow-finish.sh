#!/usr/bin/env bash
# Fixture tests for flow feature finish (local path): fast-forward when the base is an ancestor, rebase guard, rebase otherwise.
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
  git init -q -b develop "$T/r"
  R="$T/r"
  git -C "$R" remote add origin "$T/origin.git"
  git -C "$R" config gitflow.branch.develop develop
  git -C "$R" config gitflow.branch.master main
  git -C "$R" config gitflow.prefix.feature TRUST-
  commit "init" README.md
  git -C "$R" branch main
  git -C "$R" push -q origin develop main
  git -C "$R" checkout -q -b TRUST-1-demo
  LOG="$T/calls"
  : >"$LOG"
}

teardown() { rm -rf "$T"; }

commit() {
  echo "$1" >"$R/$2"
  git -C "$R" add -A && git -C "$R" commit -q -m "$1"
}

advance_develop() {
  git -C "$R" checkout -q develop
  commit "develop moves on $1" "dev-$1.txt"
  git -C "$R" push -q origin develop
  git -C "$R" checkout -q TRUST-1-demo
}

# finish <preflight exit> <guard: none|pass|refuse>
finish() {
  local hooks="function flow_preflight; echo \"preflight \$argv\" >>$LOG; return $1; end;"
  case $2 in
    pass) hooks+=" function flow_rebase_guard; echo \"guard \$argv\" >>$LOG; end;" ;;
    refuse) hooks+=" function flow_rebase_guard; echo \"guard \$argv\" >>$LOG; echo \"merge origin/\$argv[3] into the branch first, then finish\" >&2; return 1; end;" ;;
  esac
  OUT=$(cd "$R" && fish --no-config -c "source $CONF; source $FN; $hooks flow feature finish" 2>&1)
  CODE=$?
}

sha() { git -C "$R" rev-parse "$1"; }
parents() { git -C "$R" rev-list --parents -n1 "$1" | wc -w | tr -d ' '; }

t_ancestor_fast_forwards() {
  setup
  commit "feature one" a.txt
  advance_develop 1
  git -C "$R" merge -q --no-ff -m "Merge develop" develop
  commit "feature two" b.txt
  local tip merge
  tip=$(sha TRUST-1-demo)
  merge=$(sha TRUST-1-demo^)
  finish 0 refuse
  ok ff_exit "$CODE" 0
  ok ff_branch_untouched "$(sha TRUST-1-demo)" "$tip"
  ok ff_develop_at_tip "$(sha develop)" "$tip"
  ok ff_origin_develop_at_tip "$(git -C "$R" rev-parse refs/remotes/origin/develop)" "$tip"
  ok ff_branch_pushed "$(git -C "$T/origin.git" rev-parse TRUST-1-demo)" "$tip"
  ok ff_merge_kept "$(git -C "$R" rev-list --merges develop | grep -c "$merge")" 1
  ok ff_merge_two_parents "$(parents "$merge")" 3
  ok ff_preflight_ran "$(cat "$LOG")" "preflight feature TRUST-1-demo"
  teardown
}

t_ancestor_preflight_failure_moves_nothing() {
  setup
  commit "feature one" a.txt
  local dev
  dev=$(sha develop)
  finish 1 none
  ok ff_preflight_fail_exit "$CODE" 1
  ok ff_preflight_fail_develop_kept "$(sha develop)" "$dev"
  ok ff_preflight_fail_nothing_pushed "$(git -C "$T/origin.git" rev-parse -q --verify TRUST-1-demo || echo none)" none
  teardown
}

t_behind_guard_refuses() {
  setup
  commit "feature one" a.txt
  advance_develop 1
  local tip dev
  tip=$(sha TRUST-1-demo)
  dev=$(sha develop)
  finish 0 refuse
  ok refuse_exit "$CODE" 1
  ok refuse_message "$(grep -c "merge origin/develop into the branch first, then finish" <<<"$OUT")" 1
  ok refuse_branch_untouched "$(sha TRUST-1-demo)" "$tip"
  ok refuse_develop_untouched "$(sha develop)" "$dev"
  ok refuse_origin_develop_untouched "$(git -C "$T/origin.git" rev-parse develop)" "$dev"
  ok refuse_guard_args_no_preflight "$(cat "$LOG")" "guard feature TRUST-1-demo develop"
  ok refuse_not_mid_rebase "$(test -d "$R/.git/rebase-merge" -o -d "$R/.git/rebase-apply" && echo yes || echo no)" no
  teardown
}

t_behind_guard_passes_rebases() {
  setup
  commit "feature one" a.txt
  advance_develop 1
  local dev
  dev=$(sha develop)
  finish 0 pass
  ok rebase_exit "$CODE" 0
  ok rebase_onto_develop "$(sha TRUST-1-demo^)" "$dev"
  ok rebase_develop_at_tip "$(sha develop)" "$(sha TRUST-1-demo)"
  ok rebase_calls "$(tr '\n' '|' <"$LOG")" "guard feature TRUST-1-demo develop|preflight feature TRUST-1-demo|"
  teardown
}

t_behind_no_guard_rebases_and_flattens() {
  setup
  commit "feature one" a.txt
  advance_develop 1
  git -C "$R" merge -q --no-ff -m "Merge develop" develop
  advance_develop 2
  finish 0 none
  ok noguard_exit "$CODE" 0
  ok noguard_onto_develop "$(git -C "$R" merge-base --is-ancestor origin/develop TRUST-1-demo && echo yes)" yes
  ok noguard_flattened "$(git -C "$R" rev-list --merges --count develop)" 0
  ok noguard_preflight_ran "$(cat "$LOG")" "preflight feature TRUST-1-demo"
  teardown
}

t_tag_named_like_base_ignored() {
  setup
  git -C "$R" tag develop
  commit "feature one" a.txt
  advance_develop 1
  local dev
  dev=$(sha refs/heads/develop)
  finish 0 refuse
  ok tag_exit "$CODE" 1
  ok tag_guard_ran "$(cat "$LOG")" "guard feature TRUST-1-demo develop"
  ok tag_develop_untouched "$(sha refs/heads/develop)" "$dev"
  teardown
}

for t in t_ancestor_fast_forwards t_ancestor_preflight_failure_moves_nothing t_behind_guard_refuses \
  t_behind_guard_passes_rebases t_behind_no_guard_rebases_and_flattens t_tag_named_like_base_ignored; do
  "$t"
done
echo "---"
echo "$PASS passed, $FAIL failed${FAILED:+:$FAILED}"
[ "$FAIL" -eq 0 ]
