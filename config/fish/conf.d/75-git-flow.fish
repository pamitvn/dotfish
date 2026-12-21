# 75-git-flow.fish — git-flow Module: shared helpers for the `flow` command
# (Multi-Environment Flow: git-flow starts branches, GitHub PRs finish them).
# (Module metadata: modules.toml)
#
# `git flow <type> finish` always merges into main (and develop) locally. This
# Module never runs it. `flow feature finish` rebases the feature onto develop
# (unless develop is already in it),
# fast-forwards develop to it and pushes — develop is the team's working
# branch, no PR gate. `flow hotfix|release finish` rebases onto the base
# (unless the base is already in it), force-pushes with lease and opens pull
# request(s) with gh; integration into main happens on GitHub with "Rebase and
# merge" (a merge commit when the branch carries merges), and main is never
# checked out or merged on the machine. Plain `flow finish` reads the type off the
# branch prefix.
#
# Branch topology comes from git-flow's own config (gitflow.branch.master,
# gitflow.branch.develop, gitflow.prefix.*). PR targets can be overridden per
# repo with git config:
#   flow.feature.base       finish target for features (default gitflow.branch.develop)
#   flow.hotfix.base        PR base for hotfixes    (default gitflow.branch.master)
#   flow.hotfix.backmerge   second hotfix PR base   (default gitflow.branch.develop)
#   flow.release.base       PR base for releases    (default gitflow.branch.master)
#   flow.release.backmerge  second release PR base  (default gitflow.branch.develop)
#   flow.remote             remote name             (default origin)
#   flow.envs               ordered environment chain, space separated
#                           (default "<develop> <master>", e.g. "develop staging main")
#   flow.feature.finish     local (default): merge into the feature base locally
#                           and push; pr: rebase, push, open a PR instead
#
# `flow promote [from] [--draft|--auto|--merge] [--web] [-d]` moves one environment
# forward along flow.envs by opening a PR from → next (develop → staging,
# staging → main). GitHub cannot pin a merge method on a PR, so --auto enables
# auto-merge with a merge commit and --merge merges right away. Nothing is
# checked out or merged locally and NO back-merge PR is opened: the chain only
# flows forward, so develop is never rewritten under the people working on it.
# When from and next would conflict, the PR is not opened from develop itself
# (GitHub's "Resolve conflicts" button would merge staging INTO develop).
# Instead a promotion branch promote/<from>-into-<to> is cut from develop,
# the target is merged into it, you resolve there, and `flow promote` again
# pushes it and opens the PR promote/… → to. develop stays untouched. With -d
# it then goes back to from and drops the local promote/… branch.
#
# `flow init` sets all of the above (and git-flow's own keys) step by step
# for the current repo; see __flow_init.
#
# Optional gate: define `flow_preflight` in profile.local.fish. It runs on the
# rebased topic branch before anything is pushed, with $argv[1] =
# feature|hotfix|release and $argv[2] = branch name; a non-zero return aborts
# the finish.
#
# Every finish skips the rebase when the base is already in the branch (base
# merged in), so merge commits survive: a local `flow feature finish`
# fast-forwards develop to the tip, the PR path pushes the branch as it is.
# Otherwise the optional `flow_rebase_guard` (args: type, branch, the ref it
# would rebase onto) runs first; a non-zero return aborts before the rebase.
#
# Base branches are kept current, never merged: `flow <type> start` fast-forwards
# the git-flow base (develop, or master for hotfixes) from the remote before
# git-flow branches off it, and `flow sync` goes back to that base and fast-forwards it again once
# the PR has merged. A base that diverged from the remote is left alone.

# Print git config <key>, or <default> when unset/empty.
function __flow_cfg --argument-names key default
    set -l value (command git config --get $key 2>/dev/null)
    if test -n "$value"
        echo $value
    else
        echo $default
    end
end

# Resolve the topology for the current repo into __flow_* globals.
function __flow_load
    set -g __flow_remote (__flow_cfg flow.remote origin)
    set -g __flow_master (__flow_cfg gitflow.branch.master main)
    set -g __flow_develop (__flow_cfg gitflow.branch.develop develop)
    set -g __flow_prefix_feature (__flow_cfg gitflow.prefix.feature feature/)
    set -g __flow_prefix_hotfix (__flow_cfg gitflow.prefix.hotfix hotfix/)
    set -g __flow_prefix_release (__flow_cfg gitflow.prefix.release release/)
    set -g __flow_feature_base (__flow_cfg flow.feature.base $__flow_develop)
    set -g __flow_hotfix_base (__flow_cfg flow.hotfix.base $__flow_master)
    set -g __flow_hotfix_backmerge (__flow_cfg flow.hotfix.backmerge $__flow_develop)
    set -g __flow_release_base (__flow_cfg flow.release.base $__flow_master)
    set -g __flow_release_backmerge (__flow_cfg flow.release.backmerge $__flow_develop)
    set -g __flow_envs (__flow_cfg flow.envs "$__flow_develop $__flow_master" | string replace -a , ' ' | string split -n ' ')
end

function __flow_info
    set_color cyan
    echo -n '==> '
    set_color normal
    echo $argv
end

# Local branches of one topic type, for completion and listing.
function __flow_topic_branches --argument-names prefix
    command git for-each-ref --format='%(refname:short)' refs/heads/ 2>/dev/null \
        | string match -- "$prefix*"
end

# Print the full branch name for an optional short name, enforcing the prefix.
function __flow_resolve_branch --argument-names prefix name
    set -l branch
    if test -z "$name"
        set branch (command git rev-parse --abbrev-ref HEAD)
    else if string match -q -- "$prefix*" $name
        set branch $name
    else
        set branch "$prefix$name"
    end
    if not string match -q -- "$prefix*" $branch
        echo "flow: '$branch' is not a $prefix* branch (checkout it or pass the name)" >&2
        return 1
    end
    if not command git show-ref --verify --quiet refs/heads/$branch
        echo "flow: branch '$branch' does not exist locally" >&2
        return 1
    end
    echo $branch
end

# Environment branches are never finished, whatever the prefix config says.
function __flow_assert_not_protected --argument-names branch
    if contains -- $branch $__flow_master $__flow_develop $__flow_envs main staging develop
        echo "flow: refusing to finish protected branch '$branch'" >&2
        return 1
    end
end

# Submodules are ignored, as git rebase does: a checked-out submodule ahead of
# its recorded commit ("new commits") is not something flow commits or loses.
function __flow_require_clean
    if not command git diff --quiet --ignore-submodules; or not command git diff --cached --quiet --ignore-submodules
        echo "flow: working tree is dirty — commit or stash first" >&2
        return 1
    end
end

# No rebase when <remote>/<base> is already in <branch>, so its merges reach the
# PR as they are; otherwise flow_rebase_guard (type, branch, <remote>/<base>)
# may refuse before the rebase.
function __flow_rebase_onto --argument-names type branch base
    __flow_info "fetch $__flow_remote"
    command git fetch --prune $__flow_remote; or return 1
    set -l upstream $__flow_remote/$base
    if not command git show-ref --verify --quiet refs/remotes/$upstream
        echo "flow: $upstream not found" >&2
        return 1
    end
    if command git merge-base --is-ancestor refs/remotes/$upstream refs/heads/$branch
        __flow_info "$upstream is already in $branch — no rebase"
        return 0
    end
    if functions -q flow_rebase_guard
        __flow_info "rebase guard"
        if not flow_rebase_guard $type $branch $upstream
            echo "flow: rebase guard refused — nothing rebased or pushed" >&2
            return 1
        end
    end
    __flow_info "rebase $branch onto $upstream"
    if not command git rebase $upstream
        printf '\nRebase stopped on conflicts. Resolve them, then:\n    git rebase --continue\n    flow %s finish\n(or: git rebase --abort)\n' $type >&2
        return 1
    end
end

# __flow_sync_branch <base> [--checkout]
# Fetch, then fast-forward local <base> to <remote>/<base>; with --checkout,
# switch to it afterwards. Never merges: a diverged base is an error, a base
# that only exists on the remote is created tracking it, and a base with no
# remote counterpart is left as is (nothing to sync from).
function __flow_sync_branch --argument-names base
    argparse checkout -- $argv[2..-1]; or return 2
    __flow_info "fetch $__flow_remote"
    command git fetch --prune $__flow_remote; or return 1

    set -l remote_ref refs/remotes/$__flow_remote/$base
    set -l has_local (command git show-ref --verify --quiet refs/heads/$base; and echo 1)
    set -l has_remote (command git show-ref --verify --quiet $remote_ref; and echo 1)
    set -l current (command git rev-parse --abbrev-ref HEAD)

    if test -z "$has_remote"
        if test -z "$has_local"
            echo "flow: branch '$base' exists neither locally nor on $__flow_remote" >&2
            return 1
        end
        __flow_info "no $__flow_remote/$base — $base left as is"
    else if test -z "$has_local"
        __flow_info "create $base tracking $__flow_remote/$base"
        command git branch -q --track $base $__flow_remote/$base; or return 1
    else if not command git merge-base --is-ancestor $base $remote_ref
        echo "flow: local '$base' has diverged from $__flow_remote/$base — not fast-forwardable; sort it out by hand" >&2
        return 1
    else
        set -l behind (command git rev-list --count $base..$remote_ref)
        if test $behind -eq 0
            __flow_info "$base is up to date with $__flow_remote/$base"
        else
            __flow_info "fast-forward $base ($behind commits)"
            __flow_ff_to $base $remote_ref; or return 1
        end
    end

    if set -q _flag_checkout; and test $current != $base
        __flow_checkout $base; or return 1
    end
end

# Path of the *other* worktree that has <branch> checked out; fails when none
# does. Git refuses to move or check out such a branch from here ("used by
# worktree"). The current branch is never "other".
function __flow_worktree_of --argument-names branch
    test (command git rev-parse --abbrev-ref HEAD) = $branch; and return 1
    set -l wt
    for line in (command git worktree list --porcelain)
        if string match -q 'worktree *' -- $line
            set wt (string sub -s 10 -- $line)
        else if test "$line" = "branch refs/heads/$branch"
            echo $wt
            return 0
        end
    end
    return 1
end

# Fast-forward <branch> to <target> wherever it lives: here, or in the
# worktree that has it checked out (merge --ff-only there, so its files move
# with the ref and its local changes are protected), else by moving the ref.
# Callers check it is a fast-forward.
function __flow_ff_to --argument-names branch target
    set -l wt (__flow_worktree_of $branch)
    if test (command git rev-parse --abbrev-ref HEAD) = $branch
        command git merge --ff-only -q $target
    else if test -n "$wt"
        __flow_info "  ($branch is checked out in $wt — fast-forwarding there)"
        command git -C $wt merge --ff-only -q $target
    else
        command git branch -q -f $branch $target
    end
end

# Check out <branch> here. When another worktree already has it, plain
# `git checkout` fails ("already used by worktree").
function __flow_checkout --argument-names branch
    set -l wt (__flow_worktree_of $branch)
    if test -z "$wt"
        __flow_info "checkout $branch"
        command git checkout -q $branch
        return
    end
    # TODO: what should "go to <branch>" mean when it lives in worktree $wt?
    echo "flow: '$branch' is checked out in $wt — continue there (cd $wt)" >&2
    return 1
end

# Git cannot create <branch> while a parent path is itself a branch (`hotfix`
# blocks `hotfix/5.7.0`) or <branch> is a parent of one (`hotfix/5.7.0/x`).
# git-flow 0.4.1 prints its success summary regardless, so check up front.
function __flow_assert_creatable --argument-names branch
    # Walk the parent paths (a/b/c → a, a/b). No seq: BSD seq counts *down*
    # for `seq 1 0`, which made a prefix-less name like TRUST-2474 index $parts[1..0].
    set -l parts (string split / $branch)
    set -l parent
    for part in $parts[1..-2]
        set parent (string join / $parent $part)
        if command git show-ref --verify --quiet refs/heads/$parent
            echo "flow: cannot create '$branch': a branch named '$parent' is in the way" >&2
            echo "      rename it (git branch -m $parent <other>) or delete it (git branch -d $parent)" >&2
            return 1
        end
    end
    if test -n "$(command git for-each-ref --format=1 --count=1 refs/heads/$branch/)"
        echo "flow: cannot create '$branch': branches named '$branch/…' are in the way" >&2
        return 1
    end
end

# Print the topic type (feature|hotfix|release) a branch belongs to, judged by
# the git-flow prefixes; fail when none matches. hotfix and release are tested
# before feature because the feature prefix is usually the loosest (`TRUST-`).
# Callers run __flow_load first.
function __flow_type_of --argument-names branch
    if test -n "$__flow_prefix_hotfix"; and string match -q -- "$__flow_prefix_hotfix*" $branch
        echo hotfix
    else if test -n "$__flow_prefix_release"; and string match -q -- "$__flow_prefix_release*" $branch
        echo release
    else if string match -q -- "$__flow_prefix_feature*" $branch
        echo feature
    else
        return 1
    end
end

# `flow finish [name] [opts]`: pick the type from the branch's prefix — the
# given name when it carries one, else the branch you are on — then run the
# matching `flow <type> finish`.
function __flow_finish_auto
    __flow_load
    set -l positional (string match -rv -- '^-' $argv)
    set -l current (command git rev-parse --abbrev-ref HEAD 2>/dev/null)
    set -l type
    test -n "$positional[1]"; and set type (__flow_type_of $positional[1])
    test -z "$type"; and test -n "$current"; and set type (__flow_type_of $current)
    if test -z "$type"
        echo "flow: cannot tell whether '$current' is a feature, hotfix or release branch (no git-flow prefix matches) — use flow <type> finish" >&2
        return 2
    end
    __flow_info (string trim -- "$type branch — flow $type finish $argv")
    __flow_finish $type $argv
end

# `flow <type> start <name> [base] [git-flow flags]`: sync the base git-flow
# will branch from (develop; master for hotfixes), then delegate. A second
# positional overrides the base, exactly as git-flow itself accepts it.
function __flow_start --argument-names type
    if not type -q git-flow
        echo "flow: git-flow not installed (brew install git-flow)" >&2
        return 1
    end
    __flow_load
    set -l args $argv[2..-1]
    set -l positional (string match -rv -- '^-' $args)
    set -l base $__flow_develop
    test $type = hotfix; and set base $__flow_master
    test (count $positional) -ge 2; and set base $positional[2]

    set -l prefix $__flow_prefix_feature
    test $type = hotfix; and set prefix $__flow_prefix_hotfix
    test $type = release; and set prefix $__flow_prefix_release
    set -l branch "$prefix$positional[1]"
    test -n "$positional[1]"; and begin; __flow_assert_creatable $branch; or return 1; end

    if command git remote get-url $__flow_remote >/dev/null 2>&1
        __flow_sync_branch $base; or return 1
    else
        __flow_info "no remote '$__flow_remote' — starting from local $base"
    end
    command git flow $type start $args; or return 1
    # git-flow 0.4.1 prints its summary even when the checkout failed.
    if test -n "$positional[1]"; and test (command git rev-parse --abbrev-ref HEAD) != $branch
        echo "flow: git-flow did not land on '$branch' — still on "(command git rev-parse --abbrev-ref HEAD)"; ignore the summary above" >&2
        return 1
    end
end

# Finish <branch> into <base> locally, no PR: fast-forward <base> from the
# remote, rebase <branch> onto it, push <branch>, fast-forward <base> to
# <branch>, push <base>. Linear history, same result as "Rebase and merge" on
# GitHub. With delete set, local <branch> is deleted afterwards — it is in
# <base> and kept on the remote.
function __flow_finish_local --argument-names type branch base delete
    set -l has_remote (command git remote get-url $__flow_remote >/dev/null 2>&1; and echo 1)
    if test -n "$has_remote"
        __flow_sync_branch $base; or return 1
    else if not command git show-ref --verify --quiet refs/heads/$base
        echo "flow: base branch '$base' does not exist locally" >&2
        return 1
    end
    if test (command git rev-parse --abbrev-ref HEAD) != $branch
        command git checkout -q $branch; or return 1
    end
    if command git merge-base --is-ancestor refs/heads/$base refs/heads/$branch
        __flow_info "$base is already in $branch — fast-forward, no rebase"
    else
        if functions -q flow_rebase_guard
            __flow_info "rebase guard"
            if not flow_rebase_guard $type $branch $base
                echo "flow: rebase guard refused — nothing rebased or merged" >&2
                return 1
            end
        end
        __flow_info "rebase $branch onto $base"
        if not command git rebase $base
            printf '\nRebase stopped on conflicts. Resolve them, then:\n    git rebase --continue\n    flow %s finish\n(or: git rebase --abort)\n' $type >&2
            return 1
        end
    end
    if functions -q flow_preflight
        __flow_info "preflight"
        if not flow_preflight $type $branch
            echo "flow: preflight failed — nothing merged" >&2
            return 1
        end
    end
    # The feature branch must live on the remote so it can be merged partially
    # into a release later; push it before <base> moves.
    if test -n "$has_remote"
        __flow_info "push $branch"
        command git push -q --force-with-lease -u $__flow_remote $branch; or return 1
    end
    __flow_info "fast-forward $base to $branch"
    __flow_ff_to $base $branch; or return 1
    # Land on <base> as before — unless another worktree has it: then stay on
    # <branch> here (push works on refs, it needs no checkout).
    if not __flow_worktree_of $base >/dev/null
        command git checkout -q $base; or return 1
    end
    if test -n "$has_remote"
        __flow_info "push $base"
        command git push -q -u $__flow_remote $base; or return 1
    end
    if test -n "$delete"
        if test (command git rev-parse --abbrev-ref HEAD) = $branch
            __flow_checkout $base; or return 1
        end
        __flow_info "delete local $branch"
        command git branch -q -d $branch; or return 1
        __flow_info "done — $branch and $base are pushed, local $branch deleted"
        return 0
    end
    __flow_info "done — $branch and $base are pushed"
end

# -d after a PR finish or promote: back to <back>, fast-forwarded, then drop
# local <branch> — only when it is exactly what was pushed (the PR lives on
# <remote>/<branch>; git checkout <branch> brings it back) or already merged.
function __flow_drop_pushed --argument-names back branch
    __flow_sync_branch $back --checkout; or return 1
    set -l tip (command git rev-parse $branch)
    if test "$tip" = "$(command git rev-parse -q --verify refs/remotes/$__flow_remote/$branch)"
        __flow_info "delete local $branch — $__flow_remote/$branch keeps it (git checkout $branch brings it back)"
    else if __flow_is_merged $branch
        __flow_info "delete $branch — merged"
    else
        echo "flow: local '$branch' differs from $__flow_remote/$branch and is not merged — kept" >&2
        return 1
    end
    command git branch -q -D $branch
end

# Succeed when <branch> has landed: its tip is in a remote branch other than
# its own (merge commit, fast-forward), or it is the head of a merged PR
# (rebase-and-merge rewrites the commits, so only GitHub can tell).
function __flow_is_merged --argument-names branch
    command git for-each-ref --contains $branch --format='%(refname)' refs/remotes/$__flow_remote/ \
        | string match -qv -- refs/remotes/$__flow_remote/$branch
    and return 0
    type -q gh; or return 1
    set -l tip (command git rev-parse $branch)
    contains -- $tip (gh pr list --head $branch --state merged --json headRefOid --jq '.[].headRefOid' 2>/dev/null)
end

# `flow sync [branch] [-d|-D]`: go back to a base branch and fast-forward it.
# With no argument the base is inferred from the branch you are on (an
# environment branch → itself; promote/<from>-into-<to> → from; hotfix prefix
# → master; feature, release and anything else → develop). -d then deletes the
# branch you left once it is merged (see __flow_is_merged); -D deletes it
# regardless. Already on the base (after a local feature finish), the branch
# you left is git's previous one, @{-1} — taken only when it is a topic branch.
function __flow_sync
    argparse -x d,D d/delete D/force-delete -- $argv; or return 2
    __flow_load
    set -l current (command git rev-parse --abbrev-ref HEAD)
    set -l base $argv[1]
    if test -z "$base"
        set -l m (string match -r '^promote/(.+)-into-(.+)$' -- $current)
        if contains -- $current $__flow_envs
            set base $current
        else if test (count $m) -eq 3; and contains -- $m[2] $__flow_envs
            set base $m[2]
        else if string match -q -- "$__flow_prefix_hotfix*" $current
            set base $__flow_master
        else
            set base $__flow_develop
        end
    end
    __flow_require_clean; or return 1
    __flow_sync_branch $base --checkout; or return 1
    __flow_info "on $base — up to date with $__flow_remote/$base"

    set -q _flag_d; or set -q _flag_D; or return 0
    set -l leaving $current
    if test $current = $base
        # Already on the base — a local `flow feature finish` ends here. The
        # branch you left is git's previous one (@{-1}), if it is a topic branch.
        set leaving (command git rev-parse --abbrev-ref @{-1} 2>/dev/null)
        if not __flow_type_of "$leaving" >/dev/null; and not string match -q -- 'promote/*' "$leaving"
            set leaving
        end
    end
    if test -z "$leaving"; or test $leaving = HEAD; or contains -- $leaving $__flow_master $__flow_develop $__flow_envs
        or not command git show-ref --verify --quiet refs/heads/$leaving
        __flow_info "nothing to delete — no topic branch was left"
        return 0
    end
    if set -q _flag_d; and not __flow_is_merged $leaving
        echo "flow: '$leaving' is not merged on $__flow_remote (and no merged PR has its tip) — kept; -D deletes it anyway" >&2
        return 1
    end
    __flow_info "delete local $leaving"
    command git branch -q -D $leaving; or return 1
end

# __flow_open_pr <branch> <base> <title> [gh pr create flags...]
# Reuses an already-open PR for the same head/base instead of duplicating it.
function __flow_open_pr --argument-names branch base title
    set -l flags $argv[4..-1]
    set -l existing (gh pr list --head $branch --base $base --state open --json url --jq '.[0].url // empty')
    if test -n "$existing"
        __flow_info "PR already open ($branch → $base): $existing"
        return 0
    end
    __flow_info "open PR $branch → $base"
    contains -- --body $flags; or set -a flags --fill
    gh pr create --base $base --head $branch --title $title $flags
end

# `flow promote [from] [--draft] [--web]`: open the PR that moves one
# environment forward along flow.envs. Only the remote is consulted — nothing is
# checked out, merged or pushed — and no back-merge is opened: commits the
# target already has that the source lacks (hotfixes) stay where they are.
function __flow_promote
    argparse -x auto,merge -x draft,merge -x draft,auto draft web auto merge d/delete -- $argv; or return 2
    __flow_load
    set -l mode
    set -q _flag_auto; and set mode auto
    set -q _flag_merge; and set mode now
    set -l from $argv[1]
    if test -z "$from"
        set from (command git rev-parse --abbrev-ref HEAD 2>/dev/null)
        set -l m (string match -r '^promote/(.+)-into-(.+)$' -- $from)
        if test (count $m) -eq 3; and contains -- $m[2] $__flow_envs; and contains -- $m[3] $__flow_envs
            set -l flags
            set -q _flag_draft; and set -a flags --draft
            set -q _flag_web; and set -a flags --web
            __flow_info "fetch $__flow_remote"
            command git fetch --prune $__flow_remote; or return 1
            __flow_promote_finish $m[2] $m[3] "$mode" "$_flag_delete" $flags
            return
        end
    end
    set -l i (contains -i -- "$from" $__flow_envs)
    if test -z "$i"
        echo "flow: '$from' is not an environment branch (flow.envs: $__flow_envs)" >&2
        return 2
    end
    if test $i -eq (count $__flow_envs)
        echo "flow: '$from' is the last environment in the chain ($__flow_envs) — nothing to promote to" >&2
        return 2
    end
    set -l to $__flow_envs[(math $i + 1)]
    set -l flags
    set -q _flag_draft; and set -a flags --draft
    set -q _flag_web; and set -a flags --web

    __flow_info "fetch $__flow_remote"
    command git fetch --prune $__flow_remote; or return 1
    for b in $from $to
        if not command git show-ref --verify --quiet refs/remotes/$__flow_remote/$b
            echo "flow: $__flow_remote/$b not found" >&2
            return 1
        end
    end
    set -l rfrom $__flow_remote/$from
    set -l rto $__flow_remote/$to
    set -l ahead (command git rev-list --count $rto..$rfrom)
    set -l behind (command git rev-list --count $rfrom..$rto)
    if test $ahead -eq 0
        __flow_info "$to already has everything on $from — nothing to promote"
        return 0
    end
    __flow_info "$ahead commits on $from not yet on $to:"
    command git log --oneline --no-decorate -8 $rto..$rfrom | string replace -r '^' '    '
    test $ahead -gt 8; and echo "    … and "(math $ahead - 8)" more"
    if test $behind -gt 0
        __flow_info "$to has $behind commits not on $from (hotfixes?) — they stay there; nothing is merged back into $from"
    end

    # Would the merge conflict? (git ≥ 2.38; older git cannot tell — go on.)
    command git merge-tree --write-tree --no-messages $rto $rfrom >/dev/null 2>&1
    if test $status -eq 1
        __flow_promote_conflicted $from $to "$mode" "$_flag_delete" $flags
        return
    end

    if not type -q gh
        echo "flow: gh not installed — open the PR $from → $to by hand" >&2
        return 1
    end
    set -l body "Promote $from → $to ($ahead commits).

Merge with **Create a merge commit** so $to keeps $from's commits as they are.
Do not merge $to back into $from — the chain only flows forward."
    __flow_open_pr $from $to "Promote $from → $to" --body $body $flags; or return 1
    __flow_promote_merge $from $to "$mode"; or return 1
    test -z "$mode"; and __flow_info "done — merge on GitHub with 'Create a merge commit'. No back-merge into $from; nothing was touched locally."
    return 0
end

# Merge the promotion PR whose head is <head> with a merge commit — now
# (mode now) or by enabling GitHub auto-merge (mode auto), which pins the
# method whatever the button on the PR defaults to. No mode: do nothing.
function __flow_promote_merge --argument-names head to mode
    switch "$mode"
        case now
            __flow_info "merge PR $head → $to with a merge commit"
            gh pr merge $head --merge; or return 1
            __flow_info "done — $to now has $head. No back-merge; nothing was touched locally."
        case auto
            __flow_info "enable auto-merge (merge commit) for PR $head → $to"
            if not gh pr merge $head --auto --merge
                echo "flow: auto-merge could not be enabled — the repo needs 'Allow auto-merge' and a ruleset with required checks or reviews on $to. Merge it on GitHub with 'Create a merge commit'." >&2
                return 1
            end
            __flow_info "done — GitHub merges it with a merge commit once checks and reviews pass. No back-merge."
    end
end

# The promotion branch for a conflicting from → to.
function __flow_promote_branch --argument-names from to
    echo "promote/$from-into-$to"
end

# from and to conflict: cut promote/<from>-into-<to> off the remote from,
# merge the remote to into it and hand the conflicts to the user. `flow
# promote` on that branch continues with __flow_promote_finish.
function __flow_promote_conflicted --argument-names from to mode delete
    set -l flags $argv[5..-1]
    set -l pbranch (__flow_promote_branch $from $to)
    __flow_info "$from and $to conflict — resolving on $pbranch so $from itself is not touched"
    echo "    (do not use GitHub's 'Resolve conflicts' on a $from → $to PR: it merges $to into $from)"
    if command git show-ref --verify --quiet refs/heads/$pbranch
        echo "flow: '$pbranch' already exists — finish it (git checkout $pbranch; flow promote) or drop it (git branch -D $pbranch)" >&2
        return 1
    end
    __flow_require_clean; or return 1
    command git checkout -q -b $pbranch $__flow_remote/$from; or return 1
    __flow_info "merge $__flow_remote/$to into $pbranch"
    if command git merge --no-edit $__flow_remote/$to
        __flow_promote_finish $from $to "$mode" "$delete" $flags
        return
    end
    set -l again 'flow promote'
    test -n "$delete"; and set again 'flow promote -d'
    printf '\nResolve the conflicts, then:\n    git add <files>\n    git commit\n    %s\n(or give up: git merge --abort; git checkout %s; git branch -D %s)\n' $again $from $pbranch >&2
    return 1
end

# On promote/<from>-into-<to>: make sure both sides are in, push, open the PR
# promote/… → to. Nothing happens to <from>.
function __flow_promote_finish --argument-names from to mode delete
    set -l flags $argv[5..-1]
    set -l pbranch (__flow_promote_branch $from $to)
    if command git rev-parse -q --verify MERGE_HEAD >/dev/null
        echo "flow: merge still in progress on $pbranch — resolve, git add, git commit, then flow promote" >&2
        return 1
    end
    __flow_require_clean; or return 1
    for side in $from $to
        set -l ref $__flow_remote/$side
        if not command git merge-base --is-ancestor $ref HEAD
            __flow_info "$side moved on — merge $ref into $pbranch"
            if not command git merge --no-edit $ref
                printf '\nResolve the conflicts, then:\n    git add <files>\n    git commit\n    flow promote\n' >&2
                return 1
            end
        end
    end
    __flow_info "push $pbranch"
    command git push -q --force-with-lease -u $__flow_remote $pbranch; or return 1
    if not type -q gh
        echo "flow: gh not installed — open the PR $pbranch → $to by hand" >&2
        return 1
    end
    set -l body "Promote $from → $to.

$from and $to conflicted; the conflicts were resolved on this branch, cut from $from. $from itself was not touched.
Merge with **Create a merge commit**, then delete this branch. Do not merge $to back into $from."
    __flow_open_pr $pbranch $to "Promote $from → $to" --body $body $flags; or return 1
    __flow_promote_merge $pbranch $to "$mode"; or return 1
    if test -n "$delete"
        test -z "$mode"; and __flow_info "merge on GitHub with 'Create a merge commit'."
        __flow_drop_pushed $from $pbranch
        return
    end
    if test -z "$mode"
        __flow_info "done — merge on GitHub with 'Create a merge commit'. Afterwards: flow sync -d"
    else
        __flow_info "once merged: flow sync -d (back to $from, $pbranch deleted)"
    end
end

# The finish pipeline; `flow` dispatches here after argparse.
function __flow_finish --argument-names type
    argparse draft no-pr web d/delete -- $argv[2..-1]; or return 2
    __flow_load

    set -l prefix $__flow_prefix_feature
    set -l base $__flow_feature_base
    set -l backmerge
    switch $type
        case hotfix
            set prefix $__flow_prefix_hotfix
            set base $__flow_hotfix_base
            set backmerge $__flow_hotfix_backmerge
        case release
            set prefix $__flow_prefix_release
            set base $__flow_release_base
            set backmerge $__flow_release_backmerge
    end

    set -l branch (__flow_resolve_branch $prefix "$argv[1]"); or return 1
    __flow_assert_not_protected $branch; or return 1
    # Where -d returns to after a PR finish: the base `flow sync` would pick.
    set -l back $__flow_develop
    test $type = hotfix; and set back $__flow_master
    __flow_require_clean; or return 1

    # Features land on the team's working branch locally; only hotfixes and
    # releases (and promotions) go through pull requests.
    if test $type = feature; and test (__flow_cfg flow.feature.finish local) != pr
        __flow_finish_local $type $branch $base "$_flag_delete"
        return
    end

    if test (command git rev-parse --abbrev-ref HEAD) != $branch
        command git checkout -q $branch; or return 1
    end

    __flow_rebase_onto $type $branch $base; or return 1

    if functions -q flow_preflight
        __flow_info "preflight"
        if not flow_preflight $type $branch
            echo "flow: preflight failed — nothing pushed" >&2
            return 1
        end
    end

    __flow_info "push $branch (force-with-lease)"
    command git push --force-with-lease -u $__flow_remote $branch; or return 1

    if set -q _flag_no_pr
        __flow_info "done (--no-pr)"
        set -q _flag_delete; and begin; __flow_drop_pushed $back $branch; or return 1; end
        return 0
    end
    if not type -q gh
        echo "flow: gh not installed — branch pushed, open the PR by hand" >&2
        return 1
    end

    set -l pr_flags
    set -q _flag_draft; and set -a pr_flags --draft
    set -l web_flag
    set -q _flag_web; and set web_flag --web

    __flow_open_pr $branch $base $branch $pr_flags $web_flag; or return 1
    if test -n "$backmerge"; and test $backmerge != $base
        __flow_open_pr $branch $backmerge "[back-merge] $branch" $pr_flags; or return 1
    end
    if test -n "$(command git rev-list --merges -n1 refs/remotes/$__flow_remote/$base..refs/heads/$branch)"
        __flow_info "done — merge on GitHub with 'Create a merge commit': $branch has merge commits that 'Rebase and merge' would flatten. '$base' was not touched locally."
    else
        __flow_info "done — merge on GitHub with 'Rebase and merge'. '$base' was not touched locally."
    end
    set -q _flag_delete; and begin; __flow_drop_pushed $back $branch; or return 1; end
    return 0
end

# ---------------------------------------------------------------------------
# flow init — configure a repo step by step.

# Ask one question; the answer lands in $__flow_answer (Enter keeps the
# default). With --defaults, or when stdin is not a terminal, the default is
# taken without asking. Not a command substitution on purpose: inside a
# function that reads a pipeline, fish gives substitutions no stdin.
function __flow_ask --argument-names prompt default
    set -g __flow_answer $default
    if set -q __flow_init_defaults; or not isatty stdin
        return 0
    end
    set -l answer
    read -l -P "$prompt [$default]: " answer; or return 1
    set answer (string trim -- $answer)
    test -n "$answer"; and set -g __flow_answer $answer
    return 0
end

# Yes/no question; <default> is y or n. Returns 0 for yes, 1 for no, 2 on EOF.
function __flow_ask_yn --argument-names prompt default
    __flow_ask "$prompt (y/n)" $default; or return 2
    string match -qir '^y' -- $__flow_answer
end

# Does <branch> exist locally or on the configured remote?
function __flow_branch_known --argument-names branch
    command git show-ref --verify --quiet refs/heads/$branch
    or command git show-ref --verify --quiet refs/remotes/$__flow_remote/$branch
end

# Make sure <branch> exists locally: track the remote copy if only that exists,
# else offer to create it from <from> and push it.
function __flow_init_branch --argument-names branch from has_remote
    if command git show-ref --verify --quiet refs/heads/$branch
        return 0
    end
    if test -n "$has_remote"; and command git show-ref --verify --quiet refs/remotes/$__flow_remote/$branch
        __flow_info "create $branch tracking $__flow_remote/$branch"
        command git branch -q --track $branch $__flow_remote/$branch
        return
    end
    if test -z "$from"; or not command git rev-parse --verify --quiet $from >/dev/null
        echo "flow: branch '$branch' does not exist and there is nothing to create it from" >&2
        return 1
    end
    if __flow_ask_yn "Branch '$branch' does not exist — create it from '$from'?" y
        __flow_info "create $branch from $from"
        command git branch -q $branch $from; or return 1
        if test -n "$has_remote"; and __flow_ask_yn "Push '$branch' to $__flow_remote?" y
            command git push -q -u $__flow_remote $branch; or return 1
        end
    else
        echo "flow: '$branch' left missing — flow needs it; create it later with: git branch $branch $from" >&2
    end
end

# `flow init [--defaults]`: walk through every setting flow and git-flow need
# for this repo, prefilled from the current config or from what the repo looks
# like, write them with `git config`, make sure the branches exist, and print
# the result. Safe to re-run: current values become the defaults.
function __flow_init
    argparse d/defaults -- $argv; or return 2
    if not command git rev-parse --is-inside-work-tree >/dev/null 2>&1
        echo "flow: not inside a git repository" >&2
        return 1
    end
    set -q _flag_defaults; and set -g __flow_init_defaults 1

    set -l remotes (command git remote)
    set -l remote_default (__flow_cfg flow.remote (test -n "$remotes[1]"; and echo $remotes[1]; or echo origin))
    echo "flow init — answer each step, Enter keeps the [default]."
    echo

    # 1. remote
    __flow_ask "Remote to push and open PRs against" $remote_default; or return 1
    set -g __flow_remote $__flow_answer
    set -l has_remote
    if contains -- $__flow_remote $remotes
        set has_remote 1
        __flow_info "fetch $__flow_remote"
        command git fetch -q --prune $__flow_remote; or echo "flow: fetch failed — going on with what is known locally" >&2
    else
        __flow_info "no remote '$__flow_remote' yet — branches will stay local"
    end

    # 2. production and development branches
    set -l master_default (__flow_cfg gitflow.branch.master)
    if test -z "$master_default"
        set master_default main
        __flow_branch_known main; or begin; __flow_branch_known master; and set master_default master; end
    end
    __flow_ask "Production branch (git-flow's master)" $master_default; or return 1
    set -l master $__flow_answer

    set -l develop_default (__flow_cfg gitflow.branch.develop develop)
    __flow_ask "Development branch, where features land (git-flow's develop)" $develop_default; or return 1
    set -l develop $__flow_answer
    if test $develop = $master
        echo "flow: develop and master must differ" >&2
        set -e __flow_init_defaults
        return 1
    end

    # 3. environment chain
    set -l envs_default (__flow_cfg flow.envs)
    if test -z "$envs_default"
        set envs_default "$develop $master"
        if __flow_branch_known staging; and not contains -- staging $develop $master
            set envs_default "$develop staging $master"
        end
    end
    echo "  Environments are promoted forward with 'flow promote' (PR to the next one), first to last."
    __flow_ask "Environment chain, space separated" $envs_default; or return 1
    set -l envs $__flow_answer
    set -l envs_list (string replace -a , ' ' -- $envs | string split -n ' ')
    if test (count $envs_list) -lt 2
        echo "flow: the chain needs at least two branches (e.g. '$develop $master')" >&2
        set -e __flow_init_defaults
        return 1
    end
    test $envs_list[1] = $develop; or echo "  note: the chain usually starts at $develop (features land there)"
    test $envs_list[-1] = $master; or echo "  note: the chain usually ends at $master (production)"

    # 4. prefixes
    __flow_ask "Feature branch prefix" (__flow_cfg gitflow.prefix.feature feature/); or return 1
    set -l pf $__flow_answer
    __flow_ask "Hotfix branch prefix" (__flow_cfg gitflow.prefix.hotfix hotfix/); or return 1
    set -l ph $__flow_answer
    __flow_ask "Release branch prefix" (__flow_cfg gitflow.prefix.release release/); or return 1
    set -l pr $__flow_answer
    __flow_ask "Version tag prefix (git-flow)" (__flow_cfg gitflow.prefix.versiontag v); or return 1
    set -l pv $__flow_answer

    # 5. how features finish, back-merges
    echo "  Features: 'local' merges the feature into $develop on your machine and pushes (no PR);"
    echo "  'pr' rebases, pushes and opens a pull request instead (for a protected $develop)."
    __flow_ask "Finish features by" (__flow_cfg flow.feature.finish local); or return 1
    set -l ffin $__flow_answer
    if not contains -- $ffin local pr
        echo "flow: expected 'local' or 'pr'" >&2
        set -e __flow_init_defaults
        return 1
    end
    set -l bm_default y
    test (__flow_cfg flow.hotfix.backmerge $develop) = (__flow_cfg flow.hotfix.base $master); and set bm_default n
    set -l backmerge
    __flow_ask_yn "Open a [back-merge] PR into $develop when a hotfix or release finishes?" $bm_default
    set backmerge $status
    test $backmerge -eq 2; and begin; set -e __flow_init_defaults; return 1; end

    # write
    echo
    __flow_info "write git config"
    command git config gitflow.branch.master $master
    command git config gitflow.branch.develop $develop
    command git config gitflow.prefix.feature $pf
    command git config gitflow.prefix.hotfix $ph
    command git config gitflow.prefix.release $pr
    command git config gitflow.prefix.versiontag $pv
    test -n "$(__flow_cfg gitflow.prefix.support)"; or command git config gitflow.prefix.support support/
    command git config flow.remote $__flow_remote
    command git config flow.envs "$envs_list"
    if test $ffin = pr
        command git config flow.feature.finish pr
    else
        command git config --unset flow.feature.finish 2>/dev/null
    end
    if test $backmerge -eq 0
        command git config --unset flow.hotfix.backmerge 2>/dev/null
        command git config --unset flow.release.backmerge 2>/dev/null
    else
        command git config flow.hotfix.backmerge $master
        command git config flow.release.backmerge $master
    end

    # branches: master first, then along the chain, each from the one before
    __flow_info "check branches"
    __flow_init_branch $master "" $has_remote
    set -l prev $master
    for b in $envs_list[-1..1]
        test $b = $master; and continue
        __flow_init_branch $b $prev $has_remote
        set prev $b
    end
    contains -- $develop $envs_list; or __flow_init_branch $develop $master $has_remote

    set -e __flow_init_defaults
    echo
    __flow_info "done — flow config:"
    flow config
end
