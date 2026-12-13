# Developing on a machine with a network home

Some machines give you two places to put things: a local disk that belongs to
that one machine, and a network home (NFS) that follows you to every machine.
This is how to split work between them.

Site-specific facts (mount paths, host names, which repos live where) are
deliberately **not** in this repo. Keep them in a `README.md` at the top of the
network home itself: it is private, and it is readable from exactly the
machines where it matters.

## What goes where

| Thing | Where | Why |
|---|---|---|
| Git checkouts, worktrees | network home | Same state from any machine; unpushed work survives a machine swap |
| Datasets, results | network home | Capacity, shared |
| `.venv`, `.pixi`, `node_modules` | local disk | Many small files are slow on NFS, and an env built on one machine breaks on another |
| Tool caches (`~/.cache/uv`, pixi, HF) | local disk | Same reason; also lets uv hardlink from cache into the env |
| Checkpoints of a running job, temp files | local disk, copy out at the end | An NFS stall stops the job |

## uv projects

Run once per checkout, per machine:

```bash
cd <checkout on the network home>
uv-local-venv
```

`uv-local-venv` makes `.venv` a symlink to `~/.venvs/<name>` on local disk,
hides the link from git through `.git/info/exclude`, and runs `uv sync`. After
that `uv run` / `uv add` work as usual. On another machine the same link is
already there but its target is empty, so run `uv-local-venv` again there.

By hand it is:

```bash
mkdir -p ~/.venvs/<name>      # uv will not create a dangling link's target
ln -s ~/.venvs/<name> .venv
uv sync
```

## pixi projects

Once per machine:

```bash
pixi config set --global detached-environments true
```

Environments then go to pixi's cache directory instead of `.pixi/` in the
checkout.

## Failure modes

- **Env name collision.** The env is named after the checkout's directory, so
  two checkouts with the same basename would share one env. `uv-local-venv`
  records the owner in `~/.venvs/<name>.origin` and refuses; pass `--name`.
- **Different `$HOME` per machine.** The link stores an absolute path. If the
  home directory path differs between machines the link dangles; recreate it.
- **Same checkout from two machines at once.** git's index and lock files
  collide. Use a separate worktree per machine.
- **NFS server outage.** With a hard mount nothing errors; `git status` and the
  editor just hang until the server is back.
- **SQLite and file watchers.** SQLite files on NFS corrupt under concurrent
  access, and inotify does not see writes made from another machine.
- **Speed.** `git status` and tool startup are slower on NFS for large repos.
  If one repo hurts, clone that one to local disk and sync by pushing — at the
  cost that anything unpushed stays on that machine.
