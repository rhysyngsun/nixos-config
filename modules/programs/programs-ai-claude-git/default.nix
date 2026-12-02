{ ... }:
let
  # A function of `pkgs` rather than a `let` inside the home-manager module so
  # that the `perSystem` check below builds the very derivation the hook runs.
  # Both call sites get the same `pkgs` instance from pkgs-instances.nix, so
  # this is built once, not twice.
  mkForcePushGuard =
    pkgs:
    # Never `allow`, exactly like `searchGuard` in programs-ai-lean-ctx.nix and
    # the kubectl guard: a PreToolUse `allow` is a full bypass of the permission
    # system, so a guard that emits only `deny` and `ask` can subtract from what
    # is permitted and never add to it. Every gate in programs-ai-claude.nix
    # still applies on top of this.
    #
    # `--force-with-lease` already covers the case it is usually credited with.
    # With no `:<expect>` it sends the remote-tracking value as the expected old
    # value and the *server* rejects the push when its real tip differs, so a
    # branch that is merely behind is already safe.
    #
    # What the lease does not cover - and what this guard exists for - is a
    # `refs/remotes/<remote>/<branch>` updated *behind your back*: a background
    # fetch, an IDE, a `git fetch` in another worktree, a `git fetch --all` run
    # for an unrelated reason. The lease then expects the teammate's new tip,
    # the remote has that tip, the lease is satisfied, and the push eats their
    # work. That is why the check asks the remote (`git ls-remote`) instead of
    # trusting refs/remotes.
    #
    # Three outcomes:
    #
    #   1. deny - a force push with no `--force-with-lease`.
    #   2. deny - the real remote tip is not in the object store, so it has
    #      demonstrably never been seen.
    #   3. ask  - the remote tip is not in the branch and nothing shows it was
    #      accounted for: neither reachable from the branch's reflog
    #      (`--force-if-includes` semantics, which covers every rebase, squash,
    #      amend and conflict-resolved replay) nor patch-equivalent to something
    #      already in history (which covers a fresh clone with no reflog).
    #
    # (3) is an ask and not a deny because the guard cannot tell a deliberate
    # discard from a clobber, and one click is cheaper than dropping to a
    # terminal. The previous version denied it unconditionally, which denied
    # every rebase: the old tip is never an ancestor of a rebased branch.
    #
    # In a headless run (`claude -p`) an ask is refused rather than prompted, so
    # non-interactive sessions see the stricter behaviour. No regression, but
    # this is not a universal unblock.
    #
    # Fails open everywhere: bad payload, unparseable command, missing
    # upstream, non-zero git exit and network timeout all exit 0 with no
    # output, handing the call back to the normal permission flow.
    # `CLAUDE_FORCE_PUSH_GUARD_OFF=1` disables it outright.
    pkgs.writers.writePython3Bin "claude-force-push-guard"
      {
        flakeIgnore = [
          "E501" # decision reasons are single long lines
        ];
      }
      ''
        import json
        import os
        import re
        import shlex
        import subprocess
        import sys

        GIT = "${pkgs.git}/bin/git"

        SPLIT_OPS = re.compile(r"\|\||&&|[|;&\n]")
        ENV_ASSIGN = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=")

        # git global options whose value is a SEPARATE token, so the token
        # after them is never the subcommand.
        GIT_GLOBAL_WITH_VALUE = {"-C", "-c", "--git-dir", "--work-tree", "--namespace", "--exec-path", "--config-env"}

        # `git push` options whose value is a separate token.
        PUSH_WITH_VALUE = {"-o", "--push-option", "--repo", "--receive-pack", "--exec", "--signed"}

        # Refspec-expanding flags. The staleness check cannot be reduced to
        # a single src/dst pair under these, so it is skipped - the
        # no-lease denial above still applies.
        PUSH_BULK = {"--all", "--mirror", "--tags", "--prune"}

        TIMEOUT = 10

        # Reflog states treated as "tips you have seen". Git's own
        # --force-if-includes walks the whole reflog; 50 is every rebase
        # anyone does in a sitting and keeps the --not argv small.
        REFLOG_LIMIT = 50

        # Commits per side before patch-id comparison is skipped. `git
        # cherry` diffs every commit on the local-only side to build its
        # patch-id set, and a few hundred diffs is the ceiling inside the
        # 10s subprocess timeout.
        CHERRY_LIMIT = 200


        def silent():
            sys.exit(0)


        def decide(decision, reason):
            json.dump(
                {
                    "hookSpecificOutput": {
                        "hookEventName": "PreToolUse",
                        "permissionDecision": decision,
                        "permissionDecisionReason": reason,
                    }
                },
                sys.stdout,
            )
            sys.exit(0)


        def trace(proof):
            """One word on stderr naming the branch that decided this push.

            PreToolUse ignores stderr on exit 0, so this is inert in a
            session. It exists for force-push-guard-test.sh: an allow is
            silence, and without this a case could reach that silence
            through the wrong proof and still look green.
            """
            if os.environ.get("CLAUDE_FORCE_PUSH_GUARD_DEBUG"):
                print(proof, file=sys.stderr)


        def git(cwd, *args, check=True):
            try:
                proc = subprocess.run(
                    [GIT, "-C", cwd, *args],
                    capture_output=True,
                    text=True,
                    timeout=TIMEOUT,
                )
            except Exception:
                return None
            if check and proc.returncode != 0:
                return None
            return proc


        def push_segments(command):
            """Every `git push ...` argv in the command line, not just the first.

            searchGuard looks at the leading token only, which is right for
            `ls | grep foo`. It is wrong here: a force push habitually
            trails an `&&`.
            """
            out = []
            for part in SPLIT_OPS.split(command):
                try:
                    toks = shlex.split(part)
                except ValueError:
                    continue
                i = 0
                while i < len(toks) and ENV_ASSIGN.match(toks[i]):
                    i += 1
                if i >= len(toks) or os.path.basename(toks[i]) != "git":
                    continue
                i += 1
                while i < len(toks) and toks[i].startswith("-"):
                    if toks[i] in GIT_GLOBAL_WITH_VALUE:
                        i += 2
                    else:
                        i += 1
                if i < len(toks) and toks[i] == "push":
                    out.append(toks[i + 1:])
            return out


        def classify(args):
            """(forced, leased, dry_run, positionals, bulk) for one push argv."""
            forced = leased = dry_run = bulk = False
            positionals = []
            i = 0
            while i < len(args):
                a = args[i]
                if a == "--":
                    positionals.extend(args[i + 1:])
                    break
                if a.startswith("--"):
                    name = a.split("=", 1)[0]
                    if name == "--force-with-lease":
                        leased = True
                    # `--force-if-includes` is deliberately NOT a lease.
                    # git-push(1): without --force-with-lease it is a no-op,
                    # so counting it would let `git push -f
                    # --force-if-includes` past the no-lease denial and
                    # behave as a plain --force.
                    elif name == "--force":
                        forced = True
                    elif name == "--dry-run":
                        dry_run = True
                    elif name in PUSH_BULK:
                        bulk = True
                    if name in PUSH_WITH_VALUE and "=" not in a:
                        i += 2
                        continue
                elif a.startswith("-") and len(a) > 1:
                    # Short flags bundle: `git push -fu origin main`.
                    if "f" in a[1:]:
                        forced = True
                    if "n" in a[1:]:
                        dry_run = True
                    if a in PUSH_WITH_VALUE:
                        i += 2
                        continue
                else:
                    positionals.append(a)
                i += 1

            # A leading `+` on a refspec is a force push spelled another way.
            for p in positionals[1:]:
                if p.startswith("+"):
                    forced = True
            return forced, leased, dry_run, positionals, bulk


        def resolve_refs(cwd, positionals):
            """(remote, src, dst) for the push, or None if it cannot be pinned down."""
            remote = positionals[0] if positionals else None
            refspec = positionals[1] if len(positionals) > 1 else None

            if remote is None:
                proc = git(cwd, "rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}")
                if proc is None or "/" not in proc.stdout.strip():
                    return None
                remote, upstream_branch = proc.stdout.strip().split("/", 1)
                return remote, "HEAD", upstream_branch

            if refspec is None:
                proc = git(cwd, "symbolic-ref", "--short", "HEAD")
                if proc is None:
                    return None
                branch = proc.stdout.strip()
                return remote, "HEAD", branch

            spec = refspec.lstrip("+")
            if ":" in spec:
                src, dst = spec.split(":", 1)
            else:
                src = dst = spec
            if not src or not dst:
                return None
            return remote, src, dst


        def remote_tip(cwd, remote, dst):
            """The sha the remote really has for dst, or None for no opinion."""
            ref = dst if dst.startswith("refs/") else "refs/heads/" + dst
            ls = git(cwd, "ls-remote", "--heads", remote, ref)
            if ls is None:
                return None  # no network, no opinion
            for line in ls.stdout.splitlines():
                parts = line.split()
                # An ls-remote pattern matches from any slash boundary, so
                # `main` also returns refs/heads/release/main. Match the
                # ref, not whichever line came back first.
                if len(parts) == 2 and parts[1] == ref:
                    return parts[0]
            return None  # branch does not exist on the remote yet


        def push_branch(cwd, src):
            """refs/heads/<branch> this push reads from, or None.

            Reflogs are per-ref, so the one recording what has been seen is
            the reflog of the branch being pushed. --symbolic-full-name
            resolves both spellings in one call - an attached HEAD comes
            back as refs/heads/<branch> - and returns an empty string with
            exit 0 for a sha, a revision expression or a detached HEAD.
            That empty string is the signal to fall through to patch
            equivalence, which is why the test is on the output and not on
            the return code.

            Branch reflogs live in the common dir, not the per-worktree
            one, so this is correct from a linked worktree too.
            """
            proc = git(cwd, "rev-parse", "--symbolic-full-name", "--verify", "--quiet", src)
            if proc is None:
                return None
            ref = proc.stdout.strip()
            return ref if ref.startswith("refs/heads/") else None


        def seen_in_reflog(cwd, branch, remote_sha):
            """--force-if-includes, in at most two subprocesses.

            Git's own test is in_merge_bases_many(remote_tip, entries) -
            reachable FROM an entry, not equal to one. The difference is
            the ordinary case: pushed, committed once more, then rebased,
            so the remote tip is the parent of the pre-rebase entry rather
            than the entry itself.

            Membership is checked in process first because it costs nothing
            and is the plain post-rebase shape. The general test is one
            rev-list: `A --not E1..En` is empty exactly when A is an
            ancestor of some Ei, because A lies in its own ancestry, so an
            empty result forces A into the union of the entries' ancestries.
            """
            log = git(cwd, "rev-list", "--walk-reflogs", "-n", str(REFLOG_LIMIT), branch)
            if log is None:
                return False
            entries = list(dict.fromkeys(log.stdout.split()))
            if not entries:
                return False
            if remote_sha in entries:
                return True
            probe = git(cwd, "rev-list", "--max-count=1", remote_sha, "--not", *entries)
            return probe is not None and not probe.stdout.strip()


        def patch_equivalent(cwd, local_sha, remote_sha):
            """Every commit on the remote tip has a patch-equivalent copy locally.

            `git cherry <local> <remote>` is a rebase read backwards: it
            lists the commits in remote-not-local and prefixes `+` the ones
            with no matching patch on the local side. A clean replay leaves
            zero of them. This is the proof for a shallow or freshly cloned
            checkout, where there is no useful reflog to walk.

            A merge commit has no patch-id - git's patch_id_defined wants 0
            or 1 parents - so a merge on the remote side always scores `+`.
            That is the safe direction: this can fail to prove, never prove
            wrongly.
            """
            span = git(cwd, "rev-list", "--count", "--left-right", local_sha + "..." + remote_sha)
            if span is None:
                return False
            try:
                left, right = (int(n) for n in span.stdout.split())
            except ValueError:
                return False
            if left > CHERRY_LIMIT or right > CHERRY_LIMIT:
                return False
            cherry = git(cwd, "cherry", local_sha, remote_sha)
            if cherry is None:
                return False
            return not any(line.startswith("+") for line in cherry.stdout.splitlines())


        def moved_remote_reason(cwd, remote, src, dst, local_sha, remote_sha):
            count = git(cwd, "rev-list", "--count", local_sha + ".." + remote_sha)
            n = count.stdout.strip() if count else "some"
            log = git(cwd, "log", "--oneline", "--no-decorate", "-n", "10", local_sha + ".." + remote_sha)
            listing = log.stdout.rstrip() if log else "  (log unavailable)"
            return (
                f"{remote}/{dst} is at {remote_sha[:12]}, {n} commit(s) that {src} does not have:\n\n"
                f"{listing}\n\n"
                f"Nothing shows those commits were accounted for: that tip is in neither the reflog of the branch being pushed nor this history as a patch-equivalent copy. --force-with-lease will not stop this - refs/remotes/{remote}/{dst} already points at that tip, so the lease is satisfied while the work is still only on the remote.\n\n"
                f"  git fetch {remote} {dst} && git rebase {remote}/{dst}    # keep them\n\n"
                "Approve only if discarding those commits is the intent."
            )


        def check_stale(cwd, remote, src, dst):
            remote_sha = remote_tip(cwd, remote, dst)
            if remote_sha is None:
                return

            local = git(cwd, "rev-parse", "--verify", src + "^{commit}")
            if local is None:
                return
            local_sha = local.stdout.strip()

            if remote_sha == local_sha:
                trace("equal")
                return

            if git(cwd, "cat-file", "-e", remote_sha + "^{commit}") is None:
                decide(
                    "deny",
                    f"Blocked: {remote}/{dst} is at {remote_sha[:12]}, which is not in your object store - you have never fetched it.\n\n"
                    "This push would discard commits you have not seen. git will refuse it too, for what that is worth: the lease expects the value in your refs/remotes copy and the remote advertises a different one.\n\n"
                    f"  git fetch {remote} {dst}\n"
                    f"  git log --oneline {src}..{remote}/{dst}\n\n"
                    "Then rebase onto it, or come back and tell me the remote commits are meant to go."
                )

            if git(cwd, "merge-base", "--is-ancestor", remote_sha, local_sha) is not None:
                trace("ancestor")
                return

            branch = push_branch(cwd, src)
            if branch and seen_in_reflog(cwd, branch, remote_sha):
                trace("reflog")
                return

            if patch_equivalent(cwd, local_sha, remote_sha):
                trace("cherry")
                return

            trace("unproved")
            decide("ask", moved_remote_reason(cwd, remote, src, dst, local_sha, remote_sha))


        def main():
            if os.environ.get("CLAUDE_FORCE_PUSH_GUARD_OFF"):
                silent()

            try:
                payload = json.loads(sys.stdin.read())
            except Exception:
                silent()

            if payload.get("tool_name") != "Bash":
                silent()

            command = (payload.get("tool_input") or {}).get("command") or ""
            cwd = payload.get("cwd") or os.getcwd()

            for args in push_segments(command):
                forced, leased, dry_run, positionals, bulk = classify(args)
                if dry_run or not (forced or leased):
                    continue
                if forced and not leased:
                    decide(
                        "deny",
                        "Blocked: force-push without --force-with-lease.\n\n"
                        "A plain --force overwrites the remote branch whatever state it is in. --force-with-lease refuses when the remote moved since your last fetch.\n\n"
                        "  git fetch <remote> <branch>\n"
                        "  git log --oneline <branch>..<remote>/<branch>    # empty means safe\n"
                        "  git push --force-with-lease <remote> <branch>\n\n"
                        "Snapshot the tip first (git rev-parse <branch>) so an undo is one git reset --hard."
                    )
                if bulk:
                    continue
                refs = resolve_refs(cwd, positionals)
                if refs is None:
                    continue
                check_stale(cwd, *refs)

            silent()


        main()
      '';
in
{
  # Git safety as one aspect: the rules an agent reads, the hook that enforces
  # the one rule prose never enforced on its own, and the skill that walks the
  # procedure. Split out of programs-ai-claude.nix rather than added to it
  # because all three are the same concern and none of them are generic.
  flake.modules.homeManager.programs-ai-claude-git =
    { pkgs, ... }:
    let
      # github.com/rhysyngsun/agent-skills, pinned by nvfetcher. `readFile`
      # rather than the path - see the longer note in programs-ai-claude.nix
      # for why a store-path string would be written out as the rule's body.
      ruleFile =
        name: builtins.readFile "${pkgs.localSources.rhysyngsun-agent-skills.src}/rules/${name}.md";

      forcePushGuard = mkForcePushGuard pkgs;
    in
    {
      # ~/.claude/rules/git.md. Every bullet here is a postmortem of something
      # that actually happened on this machine: a stale local branch
      # force-pushed over a correct remote, and an eight-PR stack whose
      # ancestor chain was severed by replaying each child off the original
      # base instead of onto its rebased parent.
      #
      # The force-with-lease bullet is backed by the hook above, so it states
      # the fact rather than asking. The rest are procedure, which prose is
      # the right place for.
      programs.claude-code.rules.git = ruleFile "git";

      # `settings.hooks` lists concatenate across home-manager modules, so this
      # sits alongside the two lean-ctx PreToolUse entries rather than
      # replacing them. Both guards will run against a Bash call. This one can
      # answer `ask` where the other is deny-only, but the order still does not
      # matter: no command is both a search and a force push.
      programs.claude-code.settings.hooks.PreToolUse = [
        {
          matcher = "Bash";
          hooks = [
            {
              type = "command";
              command = "${forcePushGuard}/bin/claude-force-push-guard";
              # The guard's own subprocess timeout is 10s and it fails open, so
              # this bound never decides an outcome. It is generous because
              # `git ls-remote` is a network round trip; everything the two
              # proofs add on top is local git in the milliseconds.
              timeout = 20;
            }
          ];
        }
      ];

      # Exposed so the hook can be exercised by hand without starting a
      # session, and so force-push-guard-test.sh can be run against the same
      # binary the hook uses.
      home.packages = [ forcePushGuard ];

      # The third leg of this aspect, the `stacked-prs` skill, is in
      # github.com/rhysyngsun/agent-skills and reaches ~/.claude/skills/
      # through the discovery walk in programs-ai-claude-personal.nix.
      #
      # Half of it could go upstream and half could not. The `--onto`
      # procedure and the ancestor-chain check are portable and belong in
      # agent-kit/skills/process/ once they have earned their keep. The
      # `gh stack` half is machine-local: the extension is installed ad-hoc
      # with `gh extension install github/gh-stack` and is declared nowhere in
      # this flake, which is why the skill probes for it rather than assuming
      # it.
    };

  # A deviation from one-file-one-aspect, like modules/pkgs-instances.nix: the
  # check has to exercise the derivation the hook actually runs, and that only
  # exists here. `nix flake check` therefore proves the guard's behaviour, not
  # just that the module evaluates - which matters because every outcome this
  # guard can produce is invisible from the outside except as silence.
  perSystem =
    { pkgs, ... }:
    {
      checks.claude-force-push-guard =
        pkgs.runCommand "claude-force-push-guard-test"
          {
            nativeBuildInputs = with pkgs; [
              bash
              git
              jq
              coreutils
            ];
          }
          ''
            # git needs somewhere to look for a config it will not find, and the
            # test writes its fixtures under TMPDIR.
            export HOME="$TMPDIR/home"
            mkdir -p "$HOME"
            bash ${./force-push-guard-test.sh} ${mkForcePushGuard pkgs}/bin/claude-force-push-guard
            touch "$out"
          '';
    };
}
