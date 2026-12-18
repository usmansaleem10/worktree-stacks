# Stack configuration

Worktree Stacks starts a worktree's stack from a JSON file, `.worktree-stacks.json`. It looks in these places and uses the first one it finds:

1. the worktree itself, so a branch can change its own stack
2. the repository's main checkout
3. a private copy kept by the app (**Settings → Repositories → Create… → Create Private Copy**), for repositories you can't or don't want to commit it to

Editors that understand JSON Schema can check the file against [`worktree-stacks.schema.json`](worktree-stacks.schema.json): add `"$schema": "<url or path of the schema>"` at the top.

## Example

```json
{
  "name": "Django + Vite",
  "ports": { "api": 8000, "web": 5173 },
  "slotStep": 10,
  "copyFromMain": ["backend/.env"],
  "pathPrepend": ["backend/.venv/bin"],
  "env": { "VITE_API_URL": "http://localhost:{port.api}" },
  "setup": [
    { "name": "Python dependencies", "run": "uv sync", "cwd": "backend" },
    { "name": "Node dependencies", "run": "pnpm install", "cwd": "frontend" }
  ],
  "requires": [
    { "anyOf": ["backend/.venv"], "message": "Run Full Setup first." }
  ],
  "processes": [
    { "name": "api", "run": "python manage.py runserver {port.api}", "cwd": "backend" },
    { "name": "web", "run": "pnpm vite --port {port.web} --strictPort", "cwd": "frontend" }
  ]
}
```

More in [`examples/`](../examples).

## Fields

| Field | Type | Description |
| --- | --- | --- |
| `name` | string | Shown in the log header. |
| `ports` | object, **required** | Named ports for slot 0, e.g. `{ "api": 8000, "web": 5173 }`. The app only uses a slot when all of its ports are free, and a stack counts as running once all of them listen. |
| `slotStep` | integer, default `10` | How far each slot shifts every port: slot *n* uses `port + n × slotStep`. |
| `maxSlots` | integer, default `20` | How many slots may run at once. Lower it if a slot's ports would collide with another name's ports (e.g. `8000 + 8 × 10 = 8080`). |
| `copyFromMain` | array of paths | Copied from the main checkout into a new worktree when missing there, e.g. untracked `.env` files. |
| `pathPrepend` | array of paths | Put in front of `PATH`, relative to the worktree, e.g. a virtualenv's `bin`. |
| `env` | object | Environment variables for setup steps and processes. |
| `envDefaults` | object | Like `env`, but only when the variable isn't already set in your shell. |
| `slotEnv` | object | Like `env`, but only on slots other than 0. Use it to point the parts of a stack at each other's shifted ports. |
| `setup` | array of commands | Run in order by **Full Setup**, before the processes start. A failing step stops the start. |
| `requires` | array | Checked before the processes start. Each entry `{ "anyOf": [paths], "message": "…" }` fails the start with its message unless one of the paths exists. |
| `processes` | array of commands | The processes to run. Each needs `name` and `run`. |
| `procfile` | object | Read processes from a Procfile instead of, or as well as, `processes`. See below. |
| `make` | object | Run one Makefile target as the stack. See below. |
| `detect` | array of strings | Command-line keywords (e.g. `"celery"`, `"vite"`) used to find this repository's stacks that were started outside the app, so they show up and can be stopped. |
| `stopTimeout` | number, default `8` | Seconds between TERM and KILL when stopping. |

A **command** is `{ "name": "…", "run": "…", "cwd": "…" }`. `run` is a bash command; `cwd` is relative to the worktree and defaults to it. `name` is optional for setup steps.

### Procfile

```json
"procfile": {
  "path": "backend/Procfile.dev",
  "cwd": "backend",
  "replace": { "worker": [["-n local@%h", "-n local{slot}@%h"]] },
  "append": { "web": "--port {port.web}" }
}
```

- `path`: relative to the worktree. Lines are `name: command`; blank lines and `#` comments are skipped.
- `cwd`: defaults to the Procfile's folder.
- `replace`: per process, a list of `[from, to]` text replacements in its command.
- `append`: per process, text added to the end of its command.

Because each worktree's own Procfile is read, every branch keeps its own commands.

### Makefile target

```json
"make": { "target": "run_full", "cwd": ".", "args": "" }
```

- `target`: one target, run as `make <target>` in `cwd` (relative to the worktree, defaults to it), with `args` added after it.
- The target usually fixes its own ports, so a `make` stack only ever uses slot 0: Start offers to stop the repository's other stack, never to run alongside. `ports` still lists those fixed ports, so the app knows when the stack is up.
- Use `procfile` or `processes` instead when stacks should run side by side on shifted ports.

## Placeholders

Any string value can use these:

| Placeholder | Value |
| --- | --- |
| `{port.<name>}` | That port for this slot |
| `{slot}` | The slot number (0, 1, 2, …) |
| `{worktree}` | The worktree's absolute path |
| `{main}` | The main checkout's absolute path |
| `{name}` | The worktree's folder name |
| `{stateDir}` | A private folder for this worktree (`~/Library/Caches/WorktreeStacks/<id>`), e.g. for a scheduler's state file |

Setup steps and processes also get these environment variables: `WORKTREE_STACKS_SLOT`, `WORKTREE_STACKS_WORKTREE`, `WORKTREE_STACKS_MAIN` and `WORKTREE_STACKS_PORT_<NAME>` (upper case, e.g. `WORKTREE_STACKS_PORT_API`).

## Environment

Processes start with the environment of your login shell, read once when the app starts (so tools from nvm, Homebrew, asdf, mise and the like are found), then `envDefaults`, `env`, `slotEnv` and `pathPrepend` are applied in that order. After installing a tool, use **Settings → Reload Shell Environment**.

## How a stack runs

1. Fails if any of the slot's ports is in use, or the worktree already has a running stack.
2. Copies `copyFromMain` files.
3. With Full Setup, runs `setup`.
4. Checks `requires`.
5. Starts every process in its own process group and writes their output to the log, prefixed with the time and the process name.

If a process exits, the others are stopped and the stack ends. Stop sends TERM to every process group and KILL to whatever is left after `stopTimeout`.

Stacks run independently of the app: quitting the app leaves them running, and the app finds them again when it starts.
