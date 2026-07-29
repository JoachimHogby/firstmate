#!/usr/bin/env bash
# Regression test for the fm-spawn.sh spawn-base assertion (bin/fm-spawn.sh,
# validate_spawn_base next to validate_spawn_worktree).
#
# The worktree provider resolves its base from refs/remotes/origin/HEAD. When
# origin is not the remote the project actually ships from, it hands out a
# worktree based on the wrong remote, the worker branches from it, and nobody
# notices until the diff is written. fm-spawn refuses that spawn by resolving the
# project's intended base from its default branch's OWN configured upstream -
# never a literal remote name - and comparing it to the acquired worktree's HEAD.
#
# The fixtures below give every project a decoy `origin` whose main sits on a
# DIFFERENT commit than the ship remote's, so a guard that resolved the base
# through origin would pass the mismatch case and fail the matching one.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SPAWN="$ROOT/bin/fm-spawn.sh"
TMP_ROOT=$(fm_test_tmproot fm-spawn-base)

# A fake tmux that reports the leased worktree as the pane's cwd on every read,
# so the settle loop confirms immediately and the base assertion is what decides
# the spawn. Every other tmux verb is a no-op, so nothing real is launched. The
# window kill and the treehouse lease return are appended to $FM_FAKE_LOG so a
# refusal's cleanup is observable.
make_base_fakebin() {
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
case "$*" in
  *"#{pane_current_path}"*) printf '%s\n' "${FM_FAKE_PANE_PATH:-}"; exit 0 ;;
esac
case "${1:-}" in
  display-message) printf 'firstmate\n'; exit 0 ;;
  list-windows) exit 0 ;;
  kill-window) printf 'tmux %s\n' "$*" >> "${FM_FAKE_LOG:-/dev/null}"; exit 0 ;;
  has-session|new-session|new-window) exit 0 ;;
  send-keys) exit 0 ;;
esac
exit 0
SH
  cat > "$fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
set -u
printf 'treehouse %s\n' "$*" >> "${FM_FAKE_LOG:-/dev/null}"
exit 0
SH
  chmod +x "$fakebin/tmux" "$fakebin/treehouse"
  printf '%s\n' "$fakebin"
}

git_q() { git -C "$1" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' "${@:2}"; }

# make_base_case <name> <id> <topology> builds a home and a project on a
# deterministic `main`, then leases a detached worktree from it.
#
#   forked   - project ships from a non-origin remote (`ship`), with a decoy
#              `origin` one commit behind it. Worktree is at ship/main.
#   wrongbase - same topology, but the worktree is leased at origin/main: exactly
#              the wrong-remote base the guard exists to refuse.
#   ahead    - same topology, worktree at ship/main plus one extra commit: a
#              recycled pool entry still carrying someone's work.
#   untracked - same remotes, but main tracks nothing, so the project has remotes
#              and still resolves no upstream.
#   nolocalbranch - same remotes, main tracks nothing AND exists in no local ref,
#              because the clone checked out another branch.
#   noupstream - no remotes at all, so the default branch has no configured
#              upstream and the local branch is the only base there is.
#   nodefault  - no remotes and a branch named neither main nor master, so no
#              intended base can be resolved at all.
#
# Echoes: case_dir|home|proj|wt|fakebin|intended_sha|wt_sha
make_base_case() {
  local name=$1 id=$2 topology=$3 case_dir home proj wt fakebin intended wt_sha
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  proj="$case_dir/project"
  wt="$case_dir/wt"
  fakebin=$(make_base_fakebin "$case_dir/fake")
  : > "$case_dir/fake.log"
  mkdir -p "$home/data" "$home/projects" "$home/state" "$home/config"
  printf 'codex\n' > "$home/config/crew-harness"

  fm_git_init_commit "$proj"
  git_q "$proj" branch -M main
  git_q "$proj" commit --quiet --allow-empty -m 'second commit'

  if [ "$topology" = nodefault ]; then
    git_q "$proj" branch -M trunk
    intended=$(git -C "$proj" rev-parse refs/heads/trunk)
    wt_sha=$intended
  elif [ "$topology" = noupstream ]; then
    intended=$(git -C "$proj" rev-parse refs/heads/main)
    wt_sha=$intended
  else
    # The remote the project actually ships from, deliberately NOT named origin.
    git clone --quiet --bare "$proj" "$case_dir/ship.git"
    git_q "$proj" remote add ship "$case_dir/ship.git"
    git_q "$proj" fetch --quiet ship
    case "$topology" in
      untracked|nolocalbranch) ;;
      *) git_q "$proj" branch --quiet --set-upstream-to=ship/main main ;;
    esac
    # A decoy origin left one commit behind, standing in for the wrong remote
    # that origin/HEAD would resolve to.
    git clone --quiet --bare "$proj" "$case_dir/origin.git"
    git -C "$case_dir/origin.git" update-ref refs/heads/main "$(git -C "$proj" rev-parse 'main~1')"
    git_q "$proj" remote add origin "$case_dir/origin.git"
    git_q "$proj" fetch --quiet origin
    git_q "$proj" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
    intended=$(git -C "$proj" rev-parse refs/remotes/ship/main)
    # With no upstream on the default branch the guard falls through to
    # origin/HEAD, the same ref the pool bases a worktree on, so these two
    # resolve there and spawn normally rather than refusing.
    case "$topology" in
      untracked|nolocalbranch) intended=$(git -C "$proj" rev-parse refs/remotes/origin/main) ;;
    esac
    if [ "$topology" = wrongbase ]; then
      wt_sha=$(git -C "$proj" rev-parse refs/remotes/origin/main)
    else
      wt_sha=$intended
    fi
    # origin/HEAD still names main, but no local main survives the rename, so
    # there is no branch here whose upstream could be read.
    [ "$topology" != nolocalbranch ] || git_q "$proj" branch -M dev
  fi

  git_q "$proj" worktree add --quiet --detach "$wt" "$wt_sha"
  # A recycled pool entry: the intended base plus work nobody asked for.
  if [ "$topology" = ahead ]; then
    git_q "$wt" commit --quiet --allow-empty -m 'commit left by a previous tenant'
    wt_sha=$(git -C "$wt" rev-parse HEAD)
  fi
  mkdir -p "$home/data/$id"
  printf 'brief for %s\n' "$id" > "$home/data/$id/brief.md"
  touch "$home/state/.last-watcher-beat"
  printf '%s|%s|%s|%s|%s|%s|%s\n' "$case_dir" "$home" "$proj" "$wt" "$fakebin" "$intended" "$wt_sha"
}

read_base_record() {
  IFS='|' read -r CASE_DIR HOME_DIR PROJ_DIR WT_DIR FAKEBIN_DIR INTENDED_SHA WT_SHA <<EOF
$1
EOF
  FAKE_LOG="$CASE_DIR/fake.log"
}

run_base_spawn() {
  local id=$1
  FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_SPAWN_NO_GUARD=1 TMUX="fake,1,0" \
    FM_FAKE_PANE_PATH="$WT_DIR" FM_FAKE_LOG="$FAKE_LOG" \
    PATH="$FAKEBIN_DIR:$PATH" \
    "$SPAWN" "$id" "$PROJ_DIR" 2>&1
}

# A worktree on the intended base launches exactly as before and now records what
# it was built on. The intended base is the ship remote's tip, not origin's, so
# this also proves the resolution follows the project's own upstream.
test_matching_base_spawns_and_records_it() {
  local rec id out status
  id=base-match-b1
  rec=$(make_base_case base-match "$id" forked)
  read_base_record "$rec"

  out=$(run_base_spawn "$id")
  status=$?
  expect_code 0 "$status" "spawn should succeed on the intended base"
  assert_contains "$out" "spawned $id" "spawn did not report success"
  assert_grep "base=$INTENDED_SHA" "$HOME_DIR/state/$id.meta" \
    "meta did not record the resolved base commit"
  assert_no_grep "treehouse return" "$FAKE_LOG" \
    "an accepted spawn returned its own worktree to the pool"
  pass "a worktree on the project's intended base spawns and records base="
}

# The incident itself: a worktree leased from the wrong remote's tip. The spawn
# must stop before the worker starts, and name both commits.
test_wrong_base_refuses_before_launch() {
  local rec id out status
  id=base-wrong-b2
  rec=$(make_base_case base-wrong "$id" wrongbase)
  read_base_record "$rec"

  out=$(run_base_spawn "$id")
  status=$?
  expect_code 1 "$status" "spawn should refuse a worktree on the wrong base"
  assert_not_contains "$out" "spawned $id" "spawn reported success on the wrong base"
  assert_contains "$out" "wrong base" "refusal did not name the wrong base"
  assert_contains "$out" "$(git -C "$WT_DIR" rev-parse --short "$WT_SHA")" \
    "refusal did not print the worktree's own commit"
  assert_contains "$out" "$(git -C "$PROJ_DIR" rev-parse --short "$INTENDED_SHA")" \
    "refusal did not print the intended base commit"
  assert_absent "$HOME_DIR/state/$id.meta" "refused spawn still wrote task metadata"
  # Cleanup is exactly the window this spawn opened. The worktree is left as
  # found, because the base it carries is the evidence a human has to read.
  assert_no_grep "treehouse return" "$FAKE_LOG" \
    "refused spawn returned the worktree instead of leaving it for inspection"
  assert_contains "$out" "the worktree $WT_DIR was left exactly as it was found" \
    "refusal did not name the untouched worktree path it kept for inspection"
  assert_grep "tmux kill-window" "$FAKE_LOG" \
    "refused spawn left open the window it opened"
  pass "a worktree on the wrong remote's base is refused, naming both commits and the untouched path"
}

# The other half of the equality predicate: a recycled worktree sitting one
# commit AHEAD of the intended base is a base nobody chose too. An ancestor-style
# "contains the base" predicate would accept this one, so it is what pins the
# equality choice.
test_base_ahead_refuses_before_launch() {
  local rec id out status
  id=base-ahead-b5
  rec=$(make_base_case base-ahead "$id" ahead)
  read_base_record "$rec"

  out=$(run_base_spawn "$id")
  status=$?
  expect_code 1 "$status" "spawn should refuse a worktree ahead of the intended base"
  assert_not_contains "$out" "spawned $id" "spawn reported success on a worktree ahead of the base"
  assert_contains "$out" "wrong base" "refusal did not name the wrong base"
  assert_contains "$out" "$(git -C "$WT_DIR" rev-parse --short "$WT_SHA")" \
    "refusal did not print the worktree's own commit"
  assert_absent "$HOME_DIR/state/$id.meta" "refused spawn still wrote task metadata"
  # Returning this one would clean and reset away the commit the refusal just
  # reported, so the refusal never returns anything and says the worktree is
  # being kept. Cleanup is exactly the window this spawn opened.
  assert_no_grep "treehouse return" "$FAKE_LOG" \
    "refused spawn returned a worktree carrying a commit no ref keeps"
  assert_contains "$out" "the worktree $WT_DIR was left exactly as it was found" \
    "refusal did not name the untouched worktree path it kept for inspection"
  assert_grep "tmux kill-window" "$FAKE_LOG" \
    "refused spawn left open the window it opened"
  pass "a recycled worktree ahead of the intended base is refused and kept intact"
}

# The same rule seen from the other side: a refusal never touches the worktree,
# so work living only there survives it.
test_dirty_worktree_is_kept_rather_than_cleaned() {
  local rec id out status
  id=base-dirty-b8
  rec=$(make_base_case base-dirty "$id" wrongbase)
  read_base_record "$rec"
  printf 'work nobody committed\n' > "$WT_DIR/scratch.txt"

  out=$(run_base_spawn "$id")
  status=$?
  expect_code 1 "$status" "spawn should still refuse a worktree on the wrong base"
  assert_no_grep "treehouse return" "$FAKE_LOG" \
    "refused spawn returned a worktree holding untracked work"
  assert_contains "$out" "the worktree $WT_DIR was left exactly as it was found" \
    "refusal did not name the untouched worktree path it kept for inspection"
  assert_present "$WT_DIR/scratch.txt" "the untracked work did not survive the refusal"
  pass "a worktree holding untracked work is kept rather than cleaned and returned"
}

# A project that HAS remotes but resolves no upstream for its default branch has
# no declared ship remote to check against, so the guard falls through to
# refs/remotes/origin/HEAD - the same ref the pool bases its worktrees on - and
# spawns instead of refusing. The guard is a deliberate no-op for this topology
# rather than a permanent outage.
test_remoted_project_without_upstream_falls_back_to_origin_head() {
  local rec id out status
  id=base-untracked-b6
  rec=$(make_base_case base-untracked "$id" untracked)
  read_base_record "$rec"

  out=$(run_base_spawn "$id")
  status=$?
  expect_code 0 "$status" "spawn should proceed when a remoted project resolves no upstream"
  assert_contains "$out" "spawned $id" "spawn refused a project the pool can still base normally"
  assert_grep "base=$INTENDED_SHA" "$HOME_DIR/state/$id.meta" \
    "meta did not record origin/HEAD's commit as the base"
  pass "a remoted project whose default branch tracks nothing resolves origin/HEAD and spawns"
}

# origin/HEAD names a default branch that exists in no local ref. There is still a
# base to compare against - the ref the pool itself used - so this spawns too.
test_default_branch_without_local_ref_falls_back_to_origin_head() {
  local rec id out status
  id=base-nolocal-b7
  rec=$(make_base_case base-nolocal "$id" nolocalbranch)
  read_base_record "$rec"

  out=$(run_base_spawn "$id")
  status=$?
  expect_code 0 "$status" "spawn should proceed when the default branch has no local ref"
  assert_contains "$out" "spawned $id" "spawn refused a base origin/HEAD resolves fine"
  assert_grep "base=$INTENDED_SHA" "$HOME_DIR/state/$id.meta" \
    "meta did not record origin/HEAD's commit as the base"
  pass "a default branch with no local ref still resolves through origin/HEAD"
}

# A project with no remotes at all whose default branch tracks nothing still has
# one obvious base - its own local default branch - and must resolve it rather
# than crash or refuse.
test_no_upstream_resolves_local_default_branch() {
  local rec id out status
  id=base-noupstream-b3
  rec=$(make_base_case base-noupstream "$id" noupstream)
  read_base_record "$rec"

  out=$(run_base_spawn "$id")
  status=$?
  expect_code 0 "$status" "spawn should succeed when the default branch has no upstream"
  assert_contains "$out" "spawned $id" "spawn did not report success without an upstream"
  assert_grep "base=$INTENDED_SHA" "$HOME_DIR/state/$id.meta" \
    "meta did not record the local default-branch commit as the base"
  pass "a default branch with no upstream resolves to the local branch, not a crash"
}

# An unresolvable intended base is an unverifiable one, so the spawn stops the
# same way rather than launching on a base nobody can prove, and says what the
# project is missing.
test_unresolvable_default_branch_refuses_with_the_missing_requirement() {
  local rec id out status
  id=base-nodefault-b4
  rec=$(make_base_case base-nodefault "$id" nodefault)
  read_base_record "$rec"

  out=$(run_base_spawn "$id")
  status=$?
  expect_code 1 "$status" "spawn should refuse when no intended base can be resolved"
  assert_not_contains "$out" "spawned $id" "spawn reported success without a resolvable base"
  assert_contains "$out" "cannot determine the intended base" \
    "refusal did not name the unresolvable base"
  assert_absent "$HOME_DIR/state/$id.meta" "refused spawn still wrote task metadata"
  pass "a project with no resolvable default branch is refused, not launched"
}

test_matching_base_spawns_and_records_it
test_wrong_base_refuses_before_launch
test_base_ahead_refuses_before_launch
test_dirty_worktree_is_kept_rather_than_cleaned
test_remoted_project_without_upstream_falls_back_to_origin_head
test_default_branch_without_local_ref_falls_back_to_origin_head
test_no_upstream_resolves_local_default_branch
test_unresolvable_default_branch_refuses_with_the_missing_requirement

echo "# all fm-spawn-base tests passed"
