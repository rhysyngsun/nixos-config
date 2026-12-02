#!/usr/bin/env bash
# Exercise claude-force-push-guard against a real bare origin and two clones.
#
# Every case asserts the decision and, where the decision is silence, which
# proof produced it. Silence is also what a crashed guard looks like, so an
# unqualified "it allowed the push" is not evidence of anything - the guard
# emits the proof name on stderr under CLAUDE_FORCE_PUSH_GUARD_DEBUG and the
# cases below pin it.
#
# Usage: force-push-guard-test.sh [path-to-guard]
#        defaults to claude-force-push-guard on PATH.
set -euo pipefail

guard=${1:-claude-force-push-guard}
if ! command -v "$guard" >/dev/null 2>&1 && ! test -x "$guard"; then
  printf 'no guard at %s\n' "$guard" >&2
  exit 2
fi

tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT

# Hermetic git: the host's user config, hooks and templates must not reach the
# fixtures, and a commit needs an identity.
export HOME="$tmp/home"
mkdir -p "$HOME"
export GIT_CONFIG_GLOBAL="$tmp/gitconfig"
export GIT_CONFIG_SYSTEM=/dev/null
: >"$GIT_CONFIG_GLOBAL"
export GIT_AUTHOR_NAME=guard GIT_AUTHOR_EMAIL=guard@example.invalid
export GIT_COMMITTER_NAME=guard GIT_COMMITTER_EMAIL=guard@example.invalid
export GIT_EDITOR=true
unset GIT_DIR GIT_WORK_TREE

fails=0
out=""
proof=""

ask_guard() { # cwd command
  local payload
  payload=$(jq -nc --arg c "$2" --arg d "$1" \
    '{session_id:"test",tool_name:"Bash",cwd:$d,tool_input:{command:$c}}')
  # Two runs: one for the proof on stderr, one for the decision on stdout.
  # The guard is pure with respect to the repo, so this is safe.
  proof=$(CLAUDE_FORCE_PUSH_GUARD_DEBUG=1 "$guard" <<<"$payload" 2>&1 >/dev/null || true)
  out=$("$guard" <<<"$payload")
}

check() { # name want-decision want-proof cwd command
  local got
  ask_guard "$4" "$5"
  if [ -z "$out" ]; then
    got=silent
  else
    got=$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")
  fi
  if [ "$got" = "$2" ] && { [ -z "$3" ] || [ "$proof" = "$3" ]; }; then
    printf 'ok    %-42s %s %s\n' "$1" "$got" "$proof"
  else
    printf 'FAIL  %-42s want=%s/%s got=%s/%s\n' "$1" "$2" "$3" "$got" "$proof"
    fails=$((fails + 1))
  fi
}

origin=$tmp/origin.git
mine=$tmp/mine
theirs=$tmp/theirs

git init -q --bare -b main "$origin"
git init -q -b main "$mine"
git -C "$mine" remote add origin "$origin"
echo base >"$mine/shared"
git -C "$mine" add shared
git -C "$mine" commit -qm base
git -C "$mine" push -q -u origin main
git clone -q "$origin" "$theirs"

git -C "$mine" checkout -qb topic
echo t1 >>"$mine/shared"
git -C "$mine" commit -qam "topic 1"
git -C "$mine" push -q -u origin topic

# --- shape of the command line; no remote state involved --------------------
check "plain -f" deny "" "$mine" "git push -f origin topic"
check "plain --force" deny "" "$mine" "git push --force origin topic"
check "+refspec, no lease" deny "" "$mine" "git push origin +topic"
# --force-if-includes is a no-op to git without --force-with-lease, so it must
# not satisfy the no-lease denial.
check "force-if-includes alone" deny "" "$mine" "git push -f --force-if-includes origin topic"
check "compound with &&" deny "" "$mine" "echo hi && git push --force origin topic"
check "dry run" silent "" "$mine" "git push --force --dry-run origin topic"
check "not a force push" silent "" "$mine" "git push origin topic"

their_main_commit() { # file content
  git -C "$theirs" fetch -q origin
  git -C "$theirs" checkout -q main
  git -C "$theirs" merge -q --ff-only origin/main
  echo "$2" >>"$theirs/$1"
  git -C "$theirs" add "$1"
  git -C "$theirs" commit -qm "main: $2"
  git -C "$theirs" push -q origin main
}

# --- clean rebase: the remote tip IS a reflog entry --------------------------
their_main_commit other "m1"
git -C "$mine" fetch -q origin
git -C "$mine" rebase -q origin/main
check "clean rebase, lease push" silent reflog "$mine" "git push --force-with-lease origin topic"

# --- commit after push, then rebase ------------------------------------------
# The remote tip is now the PARENT of a reflog entry, not an entry. Plain set
# membership would miss this; reachability is the whole point.
git -C "$mine" push -q --force-with-lease origin topic
echo t2 >>"$mine/shared"
git -C "$mine" commit -qam "topic 2"
their_main_commit other "m2"
git -C "$mine" fetch -q origin
git -C "$mine" rebase -q origin/main
check "commit then rebase" silent reflog "$mine" "git push --force-with-lease origin topic"

# --- conflict-resolved rebase -------------------------------------------------
# Patch equivalence cannot carry this one: resolving a conflict changes the
# patch-id. Only the reflog proof covers it.
git -C "$mine" push -q --force-with-lease origin topic
their_main_commit shared "conflicting"
git -C "$mine" fetch -q origin
git -C "$mine" rebase -q origin/main || true
# Every commit on topic touches `shared`, so the replay stops once per commit
# rather than once. Resolve to distinct content each time: resolving them all
# to the same bytes makes the later commits empty and stops the rebase for a
# different reason. Bounded so a fixture bug cannot hang the build.
step=0
for _ in 1 2 3 4 5; do
  if [ ! -d "$mine/.git/rebase-merge" ] && [ ! -d "$mine/.git/rebase-apply" ]; then
    break
  fi
  step=$((step + 1))
  printf 'resolved %d\n' "$step" >"$mine/shared"
  git -C "$mine" add shared
  git -C "$mine" -c core.editor=true rebase --continue >/dev/null 2>&1 || true
done
if [ -d "$mine/.git/rebase-merge" ] || [ -d "$mine/.git/rebase-apply" ]; then
  printf 'FAIL  %-42s rebase fixture never completed\n' "conflict-resolved rebase"
  fails=$((fails + 1))
else
  check "conflict-resolved rebase" silent reflog "$mine" "git push --force-with-lease origin topic"
fi

# --- squash of three commits --------------------------------------------------
git -C "$mine" push -q --force-with-lease origin topic
for i in 1 2 3; do
  echo "p$i" >>"$mine/pile"
  git -C "$mine" add pile
  git -C "$mine" commit -qm "pile $i"
done
git -C "$mine" push -q origin topic
git -C "$mine" reset -q --soft HEAD~3
git -C "$mine" commit -qm "squashed pile"
check "squash of 3 commits" silent reflog "$mine" "git push --force-with-lease origin topic"

# --- teammate pushed to the branch, never fetched -----------------------------
git -C "$mine" push -q --force-with-lease origin topic
git -C "$theirs" fetch -q origin
git -C "$theirs" checkout -qB topic origin/topic
echo theirs >>"$theirs/theirfile"
git -C "$theirs" add theirfile
git -C "$theirs" commit -qm "their topic commit"
git -C "$theirs" push -q origin topic
echo more >>"$mine/pile"
git -C "$mine" commit -qam "mine after"
check "teammate pushed, unfetched" deny "" "$mine" "git push --force-with-lease origin topic"

# --- the case the guard exists for --------------------------------------------
# refs/remotes now points at their tip, so --force-with-lease is satisfied and
# git would take the push. Nothing shows the commit was accounted for.
git -C "$mine" fetch -q origin
check "fetched, not integrated" ask unproved "$mine" "git push --force-with-lease origin topic"

# --- fresh clone, no reflog, patch-equivalent ---------------------------------
# .git/logs is removed AFTER the rebase so the reflog proof cannot fire and
# `git cherry` has to carry it. Without the proof assertion this case would
# pass for the wrong reason.
git -C "$mine" fetch -q origin
git -C "$mine" rebase -q origin/topic
git -C "$mine" push -q --force-with-lease origin topic
their_main_commit other "m3"
fresh=$tmp/fresh
git clone -q "$origin" "$fresh"
git -C "$fresh" checkout -q topic
git -C "$fresh" rebase -q origin/main
rm -rf -- "$fresh/.git/logs"
check "fresh clone, no reflog" silent cherry "$fresh" "git push --force-with-lease origin topic"

# --- the harness is not vacuous -----------------------------------------------
CLAUDE_FORCE_PUSH_GUARD_OFF=1 check "kill switch" silent "" "$mine" "git push -f origin topic"

if [ "$fails" -ne 0 ]; then
  printf '%d case(s) failed\n' "$fails" >&2
  exit 1
fi
printf 'all cases passed\n'
