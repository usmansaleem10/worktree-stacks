# Changelog

## Unreleased

- A stack in a worktree nested inside the main checkout (e.g. `.worktrees/x`) is no longer also shown on the main checkout as "started outside the app".
- `make`: run one Makefile target as the stack, e.g. `make run_full`. It runs on slot 0 only, because the Makefile fixes the ports.

## 2.0.2

- Start also refuses the unedited npm starter that 2.0.0 wrote, so an upgraded install no longer runs `npm install` in a pnpm, yarn or bun repository.

## 2.0.1

- The starter configuration is made for the repository: its name, and its package manager (pnpm, yarn, bun or npm) from the lockfile.
- Start refuses a configuration that is still the unedited starter and opens it for editing, instead of running a guessed command that fails.

## 2.0.0

- Works with any repository: each one describes its stack in `.worktree-stacks.json` (processes or a Procfile, ports, environment, setup steps, required files).
- Several repositories at once, grouped in the menu.
- Built-in process supervisor replaces honcho and `launch-stack.sh`: per-process log prefixes, process groups, clean stop with a KILL fallback, and the stack stops if one process exits.
- Stacks keep running when the app quits and are picked up again when it starts.
- Tools are found through your login shell's environment (nvm, Homebrew, asdf, mise, …) instead of fixed paths.
- Settings window: repositories, stack configurations, open at login, how far back to list worktrees.
- Tells you when a running stack ends unexpectedly, not only when a start fails.
- Slots are read from the stack itself, so every slot is shown; logs are per worktree path, so folders with the same name don't share one.
- Universal app (Apple Silicon and Intel), versioned builds, and a release script that signs, notarizes and packages a DMG.

## 1.0.0

- First version, for the hivebuy platform only.
