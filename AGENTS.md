# Odin development

Use the odin-coding skill for package changes, raven-quint for state machines
and raven-lean for verified algorithms. Work from a reviewed invariant or theorem,
implement the smallest change that satisfies it, then run `mise run test`.
Raven writes generated traces and binaries to the directory reported by
`raven home`. Check in a minimized failing trace under tests when it becomes
a regression test. Remove old managed `.raven` links with `raven builds unlink`.

Use the homebrew-release skill for Odin CLI archives, GitHub Releases for
Homebrew, tap formula updates and installation checks.

For Odin package boundaries and dependency checks, use the
[odin-package-design skill](.agents/skills/odin-package-design/SKILL.md).

## Temporary files

Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME.
This creates `$ODIN_BUILD_ROOT/<checkout>-<hash>`, where ODIN_BUILD_ROOT
defaults to `$HOME/.builds/odin`. The hash is the first 12 hexadecimal digits
of SHA-256 of the canonical absolute checkout path. Never hardcode a checkout
name in the build root. For isolated runs use `mktemp -d "$root/run.XXXXXXXX"`.
Point TMPDIR, TMP and TEMP at that private run directory and clean up only
that run on exit. Use `RAVEN_RUN_DIR` for disposable Raven build and replay files.

Use `python3 -B scripts/odin_paths.py --logical` to display paths through
the configured root, including `~/.builds` symlinks. The default form returns
the same directory with links resolved for tools that require it. Always
quote the result. Run checks as foreground children without
opening a terminal window or creating a `.command` launcher.

## Fewer runs

- While coding: `odin check` and the tests of the changed package.
- Part finished: only its models and proofs, with `raven verify PATH`.
- Review: read the logs. Repeat only what is missing, failed or outdated.
- Same inputs, options and Raven commit already passed: reuse the result.
- Complete test suite: once, before the merge.
- What must hold: `raven quint verify`. What must be violated: `raven quint refute`.
  Exit 3 is no verdict and never a pass. At most two heavy searches at once.
