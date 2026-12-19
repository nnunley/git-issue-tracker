#!/usr/bin/env bash
# Multi-user sync and history (docs/plans/2026-10-11-multi-user-sync-design.md).
# Clones A and B of one bare remote R, as two people sharing issues.
# Usage: tests/test_sync_merge.sh [test_name...]   (default: every test)

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
export PATH="$SCRIPT_DIR/bin:$PATH"
GI="$SCRIPT_DIR/bin/git-issue"

GREEN='\033[0;32m'
RED='\033[0;31m'
NC='\033[0m'
TESTS_RUN=0
TESTS_PASSED=0

ROOT=$(mktemp -d "${TMPDIR:-/tmp}/git-issue-sync-test.XXXXXX")
trap 'rm -rf "$ROOT"' EXIT
export HOME="$ROOT/home"
export GIT_CONFIG_NOSYSTEM=1
mkdir -p "$HOME"
git config --global init.defaultBranch main

# check <name> <command...>: pass when the command exits 0
check() {
    local name="$1"; shift
    TESTS_RUN=$((TESTS_RUN + 1))
    if "$@"; then
        echo -e "  ${GREEN}PASS${NC} $name"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        echo -e "  ${RED}FAIL${NC} $name"
    fi
}

# A fresh bare remote R and clones A (Alice) and B (Bob), sync enabled in each
setup_pair() {
    local d="$ROOT/$1"
    rm -rf "$d"; mkdir -p "$d"
    R="$d/R.git"; A="$d/A"; B="$d/B"
    git init -q --bare "$R"
    git clone -q "$R" "$A" 2>/dev/null
    (cd "$A" && git config user.name Alice && git config user.email alice@example.com \
        && echo x > README && git add README && git commit -qm init && git push -q origin main 2>/dev/null)
    git clone -q "$R" "$B" 2>/dev/null
    (cd "$B" && git config user.name Bob && git config user.email bob@example.com)
    (cd "$A" && git issue setup-sync enable >/dev/null 2>&1)
    (cd "$B" && git issue setup-sync enable >/dev/null 2>&1)
}
in_A() { (cd "$A" && "$@"); }
in_B() { (cd "$B" && "$@"); }
new_issue() { GIT_ISSUE_PORCELAIN=1 git issue create "$@" 2>/dev/null | tail -1; }
ref_sha() { git rev-parse -q --verify "refs/notes/issue-$1" 2>/dev/null; }
same_text() { [[ "$1" == "$2" ]] || { echo "      want: $1"; echo "      got:  $2"; return 1; }; }

# --- Task 1: compare-and-swap writes ---------------------------------------

test_concurrent_comments_all_kept() {
    setup_pair t1a
    cd "$A"
    local id i n=8
    id=$(new_issue "Race")
    for ((i = 1; i <= n; i++)); do git issue comment "$id" "c$i" >/dev/null 2>&1 & done
    wait
    local shown missing=0
    shown=$(git issue show "$id" 2>/dev/null)
    for ((i = 1; i <= n; i++)); do grep -q "c$i\$" <<< "$shown" || missing=$((missing + 1)); done
    check concurrent_comments_all_kept test "$missing" -eq 0
}

test_noop_edit_writes_nothing() {
    setup_pair t1b
    cd "$A"
    local id other before after
    id=$(new_issue "Relates")
    other=$(new_issue "Other")
    git issue dep add "$id" relates_to "$other" >/dev/null 2>&1
    before=$(git rev-list --count "refs/notes/issue-$id")
    git issue dep add "$id" relates_to "$other" >/dev/null 2>&1
    after=$(git rev-list --count "refs/notes/issue-$id")
    check noop_edit_writes_nothing test "$before" -eq "$after"
}

test_create_never_overwrites() {
    setup_pair t1c
    cd "$A"
    local id before rc
    id=$(new_issue "Keep me")
    before=$(ref_sha "$id")
    rc=$(bash -c 'source "$1"; write_issue_data "$2" "id: $2
v: 2
title: clobber" "" >/dev/null 2>&1; echo $?' _ "$GI" "$id")
    check create_never_overwrites test "$rc" = 75 -a "$(ref_sha "$id")" = "$before"
}

# --- Task 2: the dependency index is local ---------------------------------

test_edge_index_ref_is_local() {
    setup_pair t2a
    cd "$A"
    local a b
    a=$(new_issue "Blocker"); b=$(new_issue "Blocked")
    git issue dep add "$a" blocks "$b" >/dev/null 2>&1
    check edge_index_ref_is_local \
        bash -c 'git rev-parse -q --verify refs/issue-local/dep-graph >/dev/null && ! git rev-parse -q --verify refs/notes/dep-graph >/dev/null'
}

test_legacy_edge_ref_ignored() {
    setup_pair t2b
    cd "$A"
    local a b blob tree commit
    a=$(new_issue "Real"); b=$(new_issue "Other")
    git issue dep add "$a" relates_to "$b" >/dev/null 2>&1
    # A legacy index that looks current (marker in the future), so only
    # reading it, not rescanning headers, could surface the bogus edge
    blob=$(printf '%s\n' "last_rebuilt_from: 2999-01-01T00:00:00Z" "$a blocks deadbee" | git hash-object -w --stdin)
    tree=$(printf '100644 blob %s\tedges\n' "$blob" | git mktree)
    commit=$(git commit-tree "$tree" -m legacy </dev/null)
    git update-ref refs/notes/dep-graph "$commit"
    check legacy_edge_ref_ignored bash -c "! git issue deps '$a' 2>&1 | grep -q deadbee"
}

# --- Task 3: the tracking namespace ----------------------------------------

# push_issue <id> [<remote>]: push one issue ref by hand, past the hooks
push_issue() { GIT_ISSUE_PUSHING_NOTES=1 git push -q "${2:-origin}" "refs/notes/issue-$1:refs/notes/issue-$1" 2>/dev/null; }

test_fetch_leaves_local_issue() {
    setup_pair t3a
    local id a_sha b_sha
    id=$(in_A new_issue "Shared")
    in_A push_issue "$id"
    in_B git fetch -q origin "refs/notes/issue-$id:refs/notes/issue-$id"
    in_B git issue comment "$id" "from Bob" >/dev/null 2>&1
    in_B push_issue "$id"
    b_sha=$(in_B ref_sha "$id")
    in_A git issue comment "$id" "from Alice, unpushed" >/dev/null 2>&1
    a_sha=$(in_A ref_sha "$id")
    in_A git fetch -q origin 2>/dev/null
    check fetch_leaves_local_issue test "$(in_A ref_sha "$id")" = "$a_sha" \
        -a "$(in_A git rev-parse -q --verify "refs/issue-remotes/origin/issue-$id")" = "$b_sha"
}

test_migration_replaces_forced_refspec() {
    setup_pair t3b
    cd "$A"
    git config --unset-all remote.origin.fetch 'refs/(notes|issue)' 2>/dev/null
    git config --add remote.origin.fetch '+refs/notes/*:refs/notes/*'
    local before after left
    before=$(GIT_ISSUE_PORCELAIN=1 git issue setup-sync status | awk -F'\t' '$1=="unsafe-fetch"{print $2}')
    git issue setup-sync enable >/dev/null 2>&1
    after=$(GIT_ISSUE_PORCELAIN=1 git issue setup-sync status | awk -F'\t' '$1=="unsafe-fetch"{print $2}')
    left=$(git config --get-all remote.origin.fetch | grep -c ':refs/notes/' || true)
    check migration_replaces_forced_refspec test "$before" = true -a "$after" = false -a "$left" = 0
}

test_non_origin_remote() {
    setup_pair t3c
    cd "$A"
    git remote rename origin forgejo
    git issue setup-sync enable >/dev/null 2>&1
    check non_origin_remote bash -c "git config --get-all remote.forgejo.fetch | grep -qxF '+refs/notes/issue-*:refs/issue-remotes/forgejo/issue-*'"
}

# --- Task 5: git issue sync -------------------------------------------------

# share_issue <id>: A pushes the issue and B syncs it in
share_issue() { in_A push_issue "$1"; in_B git issue sync origin >/dev/null 2>&1; }
parents() { git rev-list --parents -n1 "refs/notes/issue-$1" | wc -w | tr -d ' '; }

test_comments_merge_both_ways() {
    setup_pair t5a
    local id
    id=$(in_A new_issue "Talk")
    share_issue "$id"
    in_A git issue comment "$id" "Alice says" >/dev/null 2>&1
    in_B git issue comment "$id" "Bob says" >/dev/null 2>&1
    in_A push_issue "$id"
    in_B git issue sync origin >/dev/null 2>&1
    in_B push_issue "$id"
    in_A git issue sync origin >/dev/null 2>&1
    local a b
    a=$(in_A git issue show "$id" 2>/dev/null); b=$(in_B git issue show "$id" 2>/dev/null)
    check comments_merge_both_ways bash -c 'for d in "$0" "$1"; do grep -q "Alice says" <<< "$d" && grep -q "Bob says" <<< "$d" || exit 1; done; [[ $2 == 3 && $3 == 3 ]]' \
        "$a" "$b" "$(in_A parents "$id")" "$(in_B parents "$id")"
}

test_different_fields_merge() {
    setup_pair t5b
    local id
    id=$(in_A new_issue "Fields")
    share_issue "$id"
    in_A git issue update "$id" --priority=high >/dev/null 2>&1
    sleep 1
    in_B git issue update "$id" --role=dev >/dev/null 2>&1
    local b_updated
    b_updated=$(in_B bash -c "git cat-file -p refs/notes/issue-$id:issue | sed -n 's/^updated: //p'")
    in_A push_issue "$id"
    local out rc
    out=$(in_B git issue sync origin 2>&1); rc=$?
    local doc
    doc=$(in_B git cat-file -p "refs/notes/issue-$id:issue")
    check different_fields_merge bash -c '[[ $0 == 0 ]] && grep -q "^merged $1" <<< "$2" && grep -qx "priority: high" <<< "$3" && grep -qx "role: dev" <<< "$3" && grep -qx "updated: $4" <<< "$3"' \
        "$rc" "$id" "$out" "$doc" "$b_updated"
}

test_remote_only_issue_created() {
    setup_pair t5c
    local id
    id=$(in_B new_issue "From Bob")
    in_B push_issue "$id"
    in_A git issue sync origin >/dev/null 2>&1
    check remote_only_issue_created test "$(in_A ref_sha "$id")" = "$(in_A git rev-parse -q --verify "refs/issue-remotes/origin/issue-$id")" -a -n "$(in_A ref_sha "$id")"
}

# root_issue <id> <title>: write an issue ref with no history behind it
root_issue() {
    local blob tree
    blob=$(printf 'id: %s\nv: 2\ntitle: %s\nstatus: open\npriority: medium\ncreated: 2026-10-01T00:00:00Z\nupdated: 2026-10-01T00:00:00Z\n' "$1" "$2" | git hash-object -w --stdin)
    tree=$(printf '100644 blob %s\tissue\n' "$blob" | git mktree)
    git update-ref "refs/notes/issue-$1" "$(git commit-tree "$tree" -m "Create issue $1" </dev/null)"
}

test_id_collision_reported() {
    setup_pair t5d
    in_A root_issue c011ide "Alice's issue"
    in_B root_issue c011ide "Bob's issue"
    in_B push_issue c011ide
    local before out rc
    before=$(in_A ref_sha c011ide)
    out=$(in_A git issue sync origin 2>&1); rc=$?
    check id_collision_reported bash -c '[[ $0 == 1 ]] && grep -q "^collision c011ide" <<< "$1" && [[ $2 == "$3" ]]' \
        "$rc" "$out" "$before" "$(in_A ref_sha c011ide)"
}

test_deps_after_sync() {
    setup_pair t5e
    local a b
    a=$(in_A new_issue "Blocker"); b=$(in_A new_issue "Blocked")
    share_issue "$a"; share_issue "$b"
    in_B git issue dep add "$a" blocks "$b" >/dev/null 2>&1
    in_B push_issue "$a"; in_B push_issue "$b"
    in_A git issue sync origin >/dev/null 2>&1
    check deps_after_sync bash -c 'grep -q "$1" <<< "$0" && ! grep -q dep-graph <<< "$2"' \
        "$(in_A git issue deps "$a" 2>&1)" "$b" "$(git ls-remote "$R" 2>/dev/null)"
}

# --- Task 6: conflicts and resolve ------------------------------------------

# diverge_status: in the current pair, an issue A closed and pushed while B
# set it blocked, so B's next sync finds a status conflict; prints the id
diverge_status() {
    local id
    id=$(in_A new_issue "Contested")
    share_issue "$id"
    in_A git issue close "$id" >/dev/null 2>&1
    in_A push_issue "$id"
    in_B git issue update "$id" --status=blocked >/dev/null 2>&1
    echo "$id"
}

test_status_conflict_resolved() {
    local id out show list rc_partial rc_full after
    setup_pair t6a
    id=$(diverge_status)
    out=$(in_B git issue sync origin 2>&1)
    show=$(in_B git issue show "$id" 2>&1)
    list=$(in_B git issue list 2>&1)
    in_B git issue resolve "$id" priority=low >/dev/null 2>&1; rc_partial=$?
    in_B git issue resolve "$id" status=closed >/dev/null 2>&1; rc_full=$?
    after=$(in_B git issue show "$id" 2>&1)
    check status_conflict_resolved bash -c '
        grep -q "^conflict $1 status$" <<< "$2" || { echo "      sync: $2"; exit 1; }
        grep -q "status: blocked | closed" <<< "$3" || { echo "      show: $3"; exit 1; }
        grep -q "!$1" <<< "$4" || { echo "      list: $4"; exit 1; }
        [[ $5 == 2 && $6 == 0 && $7 == 3 ]] || { echo "      rc partial=$5 full=$6 words=$7"; exit 1; }
        grep -qx "status: closed" <<< "$8" && ! grep -q "Conflict with" <<< "$8"' _ \
        "$id" "$out" "$show" "$list" "$rc_partial" "$rc_full" "$(in_B parents "$id")" "$after"
}

# --- Task 7: the hooks -------------------------------------------------------

# commit_and_push [<remote>]: a new code commit pushed normally, so the
# pre-push hook runs; the push's stderr is left in $ROOT/push.err
commit_and_push() {
    echo "$RANDOM" >> README && git add README && git commit -qm change
    git push -q "${1:-origin}" HEAD 2>"$ROOT/push.err"
}
remote_sha() { git --git-dir="$R" rev-parse -q --verify "refs/notes/issue-$1" 2>/dev/null; }

test_diverged_push_refused() {
    setup_pair t7a
    local id before rc soft
    id=$(diverge_status)
    before=$(remote_sha "$id")
    in_B commit_and_push; rc=$?
    local err; err=$(cat "$ROOT/push.err")
    in_B bash -c 'echo x >> README && git add README && git commit -qm soft && GIT_ISSUE_PUSH_SOFT=1 git push -q origin HEAD 2>/dev/null'; soft=$?
    check diverged_push_refused bash -c '[[ $0 != 0 && $3 == 0 && $4 == "$5" ]] && grep -qF "run \`git issue sync origin\` first" <<< "$1" && grep -q "$2" <<< "$1"' \
        "$rc" "$err" "$id" "$soft" "$before" "$(remote_sha "$id")"
}

test_push_after_resolve_succeeds() {
    setup_pair t7b
    local id rc
    id=$(diverge_status)
    in_B git issue sync origin >/dev/null 2>&1
    in_B git issue resolve "$id" status=closed >/dev/null 2>&1
    in_B commit_and_push; rc=$?
    check push_after_resolve_succeeds test "$rc" = 0 -a "$(remote_sha "$id")" = "$(in_B ref_sha "$id")"
}

test_no_change_pushes_nothing() {
    setup_pair t7c
    cd "$A"
    new_issue "One" >/dev/null; new_issue "Two" >/dev/null
    commit_and_push
    git issue sync origin >/dev/null 2>&1
    echo y >> README && git add README && git commit -qm again
    local out trace
    out=$(GIT_TRACE="$ROOT/trace" git push origin HEAD 2>&1)
    check no_change_pushes_nothing bash -c '! grep -q Pushing <<< "$0" && ! grep -q ls-remote "$1"' "$out" "$ROOT/trace"
}

test_first_push_without_tracking_refs() {
    setup_pair t7d
    cd "$A"
    local R2="$ROOT/t7d/R2.git"
    git init -q --bare "$R2"
    git remote add r2 "$R2"
    new_issue "a" >/dev/null; new_issue "b" >/dev/null; new_issue "c" >/dev/null
    commit_and_push r2
    check first_push_without_tracking_refs test "$(git ls-remote "$R2" 'refs/notes/issue-*' | wc -l | tr -d ' ')" = 3
}

# A push that names an issue ref itself: the hook leaves that ref to git's
# push and sends only the other changed issues, so the push succeeds
test_push_naming_issue_ref() {
    setup_pair t7g
    cd "$A"
    local named other rc=0
    named=$(new_issue "Named"); other=$(new_issue "Other")
    git push -q origin "refs/notes/issue-$named:refs/notes/issue-$named" >/dev/null 2>&1 || rc=$?
    check push_naming_issue_ref bash -c '[[ $0 == 0 ]] \
        && [[ $(git ls-remote origin "refs/notes/issue-$1" | cut -f1) == $(git rev-parse "refs/notes/issue-$1") ]] \
        && [[ $(git ls-remote origin "refs/notes/issue-$2" | cut -f1) == $(git rev-parse "refs/notes/issue-$2") ]] \
        && [[ $(git rev-parse -q --verify "refs/issue-remotes/origin/issue-$1") == $(git rev-parse "refs/notes/issue-$1") ]] \
        && [[ $(git rev-parse -q --verify "refs/issue-remotes/origin/issue-$2") == $(git rev-parse "refs/notes/issue-$2") ]]' \
        "$rc" "$named" "$other"
}

# Under a hook manager (prek, pre-commit) the hook runs as pre-push.legacy
# behind a shim. Like theirs, this shim marks the legacy hook as running and
# refuses to run again inside it, so a nested push that runs hooks is refused:
# the issue note and the commit notes must still reach the remote
test_push_under_hook_manager_shim() {
    setup_pair t7h
    cd "$A"
    local hooks id rc
    hooks=$(git rev-parse --git-path hooks)
    mv "$hooks/pre-push" "$hooks/pre-push.legacy"
    printf '#!/bin/sh\n[ -n "$SHIM_RUNNING_LEGACY" ] && { echo "shim: nested push refused" >&2; exit 1; }\nSHIM_RUNNING_LEGACY=1 exec "$(dirname "$0")/pre-push.legacy" "$@"\n' > "$hooks/pre-push"
    chmod +x "$hooks/pre-push"
    id=$(new_issue "Behind a shim")
    git notes add -m "a commit note" HEAD
    commit_and_push; rc=$?
    check push_under_hook_manager_shim test "$rc" = 0 -a -n "$id" \
        -a "$(remote_sha "$id")" = "$(ref_sha "$id")" \
        -a "$(git --git-dir="$R" rev-parse -q --verify refs/notes/commits)" = "$(git rev-parse refs/notes/commits)"
}

test_post_merge_runs_sync() {
    setup_pair t7e
    local id
    id=$(in_A new_issue "Pulled")
    in_A commit_and_push
    in_B git pull -q origin main >/dev/null 2>&1
    in_B git issue comment "$id" "Bob was here" >/dev/null 2>&1
    in_B commit_and_push
    in_A git issue comment "$id" "Alice, not pushed yet" >/dev/null 2>&1
    in_A git pull -q --no-rebase origin main >/dev/null 2>&1
    check post_merge_runs_sync bash -c 'grep -q "Bob was here" <<< "$0" && grep -q "Alice, not pushed yet" <<< "$0"' "$(in_A git issue show "$id" 2>&1)"
}

test_hooks_use_named_remote() {
    setup_pair t7f
    in_A git remote rename origin forgejo 2>/dev/null
    in_B git remote rename origin forgejo 2>/dev/null
    in_A git issue setup-sync enable >/dev/null 2>&1
    in_B git issue setup-sync enable >/dev/null 2>&1
    local id rc
    id=$(in_A new_issue "Named")
    in_A push_issue "$id" forgejo
    in_B git issue sync forgejo >/dev/null 2>&1
    in_A git issue close "$id" >/dev/null 2>&1
    in_A push_issue "$id" forgejo
    in_B git issue update "$id" --status=blocked >/dev/null 2>&1
    in_B commit_and_push forgejo; rc=$?
    check hooks_use_named_remote bash -c '[[ $0 != 0 ]] && grep -qF "run \`git issue sync forgejo\` first" "$1"' "$rc" "$ROOT/push.err"
}

# --- Task 8: history ---------------------------------------------------------

test_commit_message_names_change() {
    setup_pair t8a
    cd "$A"
    local id
    id=$(new_issue "Close me")
    git issue close "$id" >/dev/null 2>&1
    check commit_message_names_change same_text "status: open → closed" "$(git log -1 --format=%s "refs/notes/issue-$id")"
}

test_log_shows_history() {
    setup_pair t8b
    local id log
    id=$(diverge_status)
    in_B git issue sync origin >/dev/null 2>&1
    in_B git issue resolve "$id" status=closed >/dev/null 2>&1
    log=$(in_B git issue log "$id" 2>&1)
    check log_shows_history bash -c '
        grep -q "Alice alice@example.com" <<< "$0" && grep -q "Bob bob@example.com" <<< "$0" \
        && grep -qx "  status: open → closed" <<< "$0" && grep -qx "  status: open → blocked" <<< "$0" \
        && grep -qx "  status: closed (resolved)" <<< "$0" || { echo "$0" | sed "s/^/      /"; exit 1; }' "$log"
}

test_log_reads_old_generic_commits() {
    setup_pair t8c
    cd "$A"
    local id data blob tree commit
    id=$(new_issue "Old style")
    data=$(git cat-file -p "refs/notes/issue-$id:issue" | sed 's/^priority: medium$/priority: high/')
    blob=$(printf '%s\n' "$data" | git hash-object -w --stdin)
    tree=$(printf '100644 blob %s\tissue\n' "$blob" | git mktree)
    commit=$(git commit-tree "$tree" -p "refs/notes/issue-$id" -m "Update issue $id" </dev/null)
    git update-ref "refs/notes/issue-$id" "$commit"
    check log_reads_old_generic_commits bash -c 'grep -qx "  priority: medium → high" <<< "$0"' "$(git issue log "$id" 2>&1)"
}

# --- Final review fixes ------------------------------------------------------

test_concurrent_dep_adds_all_kept() {
    setup_pair f1
    cd "$A"
    local a i n=8 others=() fails=0
    a=$(new_issue "Hub")
    for ((i = 1; i <= n; i++)); do others+=("$(new_issue "spoke $i")"); done
    for ((i = 0; i < n; i++)); do (git issue dep add "$a" relates_to "${others[$i]}" >/dev/null 2>&1 || echo fail >> "$ROOT/f1.fails") & done
    wait
    [[ -f "$ROOT/f1.fails" ]] && fails=$(wc -l < "$ROOT/f1.fails" | tr -d ' ')
    local kept
    kept=$(git cat-file -p "refs/notes/issue-$a:issue" | sed -n 's/^relates_to: //p' | tr ',' '\n' | grep -c .)
    check concurrent_dep_adds_all_kept test "$fails" = 0 -a "$kept" = "$n"
}

test_sync_with_legacy_refspec_keeps_local() {
    setup_pair f2
    local id
    id=$(in_A new_issue "Legacy clone")
    share_issue "$id"
    in_B git config --add remote.origin.fetch '+refs/notes/*:refs/notes/*'
    in_B git issue comment "$id" "Bob, unpushed" >/dev/null 2>&1
    in_A git issue comment "$id" "Alice, pushed" >/dev/null 2>&1
    in_A push_issue "$id"
    in_B git issue sync origin >/dev/null 2>&1
    local shown; shown=$(in_B git issue show "$id" 2>&1)
    check sync_with_legacy_refspec_keeps_local bash -c 'grep -q "Bob, unpushed" <<< "$0" && grep -q "Alice, pushed" <<< "$0"' "$shown"
}

test_fetch_then_push_not_blocked() {
    setup_pair f3
    local id rc
    id=$(in_A new_issue "Behind")
    in_A commit_and_push
    in_B git pull -q --no-rebase origin main >/dev/null 2>&1
    in_B git issue comment "$id" "Bob moves it on" >/dev/null 2>&1
    in_B commit_and_push
    in_A git fetch -q origin 2>/dev/null
    in_A git rebase -q origin/main 2>/dev/null   # a rebase runs no post-merge hook, so nothing syncs
    in_A commit_and_push; rc=$?
    check fetch_then_push_not_blocked test "$rc" = 0
}

test_notes_refused_for_other_reason_warns() {
    setup_pair f4
    cd "$A"
    local R2="$ROOT/f4/R2.git" rc
    git init -q --bare "$R2"
    printf '#!/bin/sh\ncase "$1" in refs/notes/*) echo "notes not accepted here" >&2; exit 1 ;; esac\n' > "$R2/hooks/update"
    chmod +x "$R2/hooks/update"
    git remote add deploy "$R2"
    new_issue "Local only" >/dev/null
    commit_and_push deploy; rc=$?
    check notes_refused_for_other_reason_warns test "$rc" = 0 -a -n "$(git --git-dir="$R2" rev-parse -q --verify main)"
}

test_phantom_origin_not_tracked() {
    setup_pair f5
    cd "$A"
    git remote rename origin forgejo 2>/dev/null
    git config --add remote.origin.fetch '+refs/notes/*:refs/notes/*'
    git issue setup-sync enable >/dev/null 2>&1
    local rc; git issue sync >/dev/null 2>&1; rc=$?
    check phantom_origin_not_tracked bash -c '[[ $0 == 0 ]] && ! git config --get-all remote.origin.fetch 2>/dev/null | grep -q issue-remotes' "$rc"
}

test_user_notes_refspec_kept() {
    setup_pair f6
    cd "$A"
    git config --add remote.origin.fetch '+refs/notes/review:refs/notes/review'
    git issue setup-sync enable >/dev/null 2>&1
    check user_notes_refspec_kept bash -c 'git config --get-all remote.origin.fetch | grep -qxF "+refs/notes/review:refs/notes/review"'
}

# ---------------------------------------------------------------------------

ALL_TESTS=$(declare -F | awk '$3 ~ /^test_/ {print $3}')
if [[ $# -gt 0 ]]; then ALL_TESTS=$(printf 'test_%s\n' "$@"); fi
echo "git-issue multi-user sync tests"
for t in $ALL_TESTS; do (set +e; "$t"); r=$?; done 2>&1 | tee "$ROOT/out"
TESTS_RUN=$(grep -c 'PASS\|FAIL' "$ROOT/out")
TESTS_PASSED=$(grep -c 'PASS' "$ROOT/out")
echo "$TESTS_PASSED/$TESTS_RUN passed"
[[ "$TESTS_PASSED" -eq "$TESTS_RUN" ]]
