# Contributing

Bug reports, fixes, and improvements are welcome. This file describes what
that looks like for this repo.

## What this repo is (and isn't)

This is a **template** for building and source-debugging out-of-tree Linux
kernel modules. The lab tooling lives in `Makefile`, `scripts/`,
`.vscode/`, `host/`, and the docs. The example module under
`examples/chuck_norise/` exists to demonstrate the workflow end-to-end.

PRs that **belong** here:

- Bugs in the lab tooling — broken scripts, wrong assumptions about target
  state, scripts that fail on re-run, unclear error messages.
- Support for a new target OS family (currently only Ubuntu). See the
  `TARGET_OS` checks in scripts 01 and 02 for where to add a backend.
- New debug methods that fit the `<endpoint> -> GDB` shape (anything
  speaking the GDB remote serial protocol).
- Documentation that fixes misleading or missing information.
- Quality-of-life improvements: better error messages, more idempotent
  re-runs, faster sync, smaller artifact dirs.

PRs that **do not** belong here:

- Changes to `module/` (that's the user's slot; we keep it as a placeholder
  with just a README).
- New example modules under `examples/`. We keep one example focused and
  small so it stays useful as a walkthrough.
- Project-management features (work logs, task tracking, etc.). The lab
  stays focused on build + debug.

## Reporting bugs

Open an issue with:

- Your **dev host** (distro, version, kernel) and **target VM** (distro,
  version, kernel, hypervisor).
- The debug method you tried (`kgdb` or `qemu`) and the endpoint you
  pointed it at.
- The command you ran and the full output. For deploy failures, attach
  `.gdb/<target>-<method>-loader.log`.
- What you expected, what happened instead.

## Submitting changes

1. Fork and branch from `main`.
2. Make focused commits — one logical change per commit. The git history
   should read top-to-bottom as a small set of intentional steps.
3. Keep scripts shellcheck-clean (`shellcheck -x scripts/lib/common.sh
   scripts/0*.sh`) and bash-syntax-clean (`bash -n`).
4. Update docs in the same PR. If you touched a script, check `README.md`
   and `module/README.md` for anything the change makes inaccurate.
5. Open a PR with a description that explains *why* the change is needed,
   not just what it does. The diff already says what.

## Style

- **Shell:** tabs for indentation. `set -euo pipefail` at the top of every
  script. Errors via the `die` helper. Use `lab_*` helpers from
  `scripts/lib/common.sh` for SSH/SCP/rsync — do not call those binaries
  directly from numbered scripts.
- **Makefile:** tabs for recipes. Explicit `.PHONY` declarations.
- **Markdown:** wrap prose at ~80 columns. Use fenced code blocks with
  language tags.
- **JSON (VS Code config):** 2-space indent, trailing newline.

The repo includes an `.editorconfig` that captures these — most editors
will apply it automatically.

## Testing changes locally

There is no automated test suite for the build/debug flow (it requires real
hardware-or-VM targets). Before sending a PR:

- Run `bash -n scripts/0*.sh scripts/lib/*.sh` to catch syntax errors.
- If you have `shellcheck`, run it too: `shellcheck -x scripts/lib/common.sh
  scripts/0*.sh`.
- Smoke-test the full chain against at least one target VM you have access
  to: `01 --debug-symbols` → reboot → `02` → `03` → `04` → F5 in VS Code
  → set breakpoints in both your module and a kernel function and confirm
  both bind.
