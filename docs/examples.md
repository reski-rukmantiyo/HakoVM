# Command examples

Examples for each `hako` subcommand. Run `hako <subcommand> --help` for the
full list of options.

## Setup

```bash
hako setup                      # download kernel, cache vminit + alpine
hako setup --force              # re-download kernel
hako pull python:3.12-alpine    # cache an image so later boots work offline
```

## One-shot commands

```bash
hako run -- uname -a
hako run --image python:3.12-alpine -- python3 -c 'print(2+2)'
hako run --cpus 4 --memory 4096 --fs-size 8192 --image ubuntu:24.04 -- nproc
hako run --cwd /tmp --env FOO=bar -- /bin/sh -c 'pwd; echo $FOO'
hako run --timeout 10 -- /bin/sh -c 'sleep 60'      # exit 124
hako run --lean -- /bin/true                        # ~30 ms faster boot
```

## Share host files

```bash
hako run --mount "$PWD:/work" --cwd /work -- ls -la
hako run --mount /tmp/out:/out -- /bin/sh -c 'echo hi > /out/result.txt'
```

## Network

Networking is off by default.

```bash
hako run --network --image python:3.12-alpine -- pip install requests
```

## Interactive shell

```bash
hako run -t -- /bin/sh
hako run -t --image ubuntu:24.04 -- /bin/bash
```

## Persistent sandboxes

`hako up` boots a VM that stays up until `hako down` or its idle timeout
(30 minutes by default). Each `hako exec` runs a new command in it.

```bash
hako up dev --network --image python:3.12-alpine
hako exec dev -- pip install requests
hako exec -t dev                        # interactive shell; /bin/sh when no command is given
hako exec -t dev -- /bin/sh -l
echo data | hako exec -i dev -- wc -c   # forward stdin
hako commit save dev dev-snap           # save the disk while it runs
hako ps
hako down dev --commit dev-final
```

Closing the terminal of a `hako exec -t` stops that command. The sandbox stays up.

## Save state (commit)

Without `-t`, the commit is saved only if the command exits 0. With `-t`,
the commit is saved however the session ends: `exit`, Ctrl-D, `poweroff`
inside the VM, or closing the terminal. hako does not commit after
`--timeout` expires or if the VM does not stop cleanly.

```bash
# Install once and save the result.
hako run --network --image python:3.12-alpine --commit py-deps -- pip install numpy pandas

# Boot from the commit. Each run gets a fresh copy-on-write clone.
hako run --from py-deps -- python3 -c 'import pandas; print(pandas.__version__)'

# Build a new commit on top of an existing one.
hako run --network --from py-deps --commit py-ml -- pip install scikit-learn

# Interactive session, saved back to the same commit on exit.
hako run -t --from py-deps --commit py-deps -- /bin/sh
```

## systemd and Docker

`--systemd` needs an image that contains systemd. See the README section
"systemd and Docker inside the VM" for how to build `u26-systemd`.

```bash
hako run -t --systemd --network --memory 2048 --from u26-systemd --commit u26-systemd -- su - ubuntu
hako run --systemd --from u26-systemd -- systemctl is-system-running
hako run --privileged --from u26-systemd -- /bin/sh -c 'mount | head'
```

## List and remove

```bash
hako ls                  # running sandboxes and saved commits
hako commit ls           # commits only
hako commit rm py-ml
hako commit resize py-deps --size 16384   # grow to 16 GiB in place
hako run --from py-deps --fs-size 16384 -- df -h /   # grow this run's copy only
```

Growing needs e2fsprogs; `hako setup` installs it with Homebrew. The guest
cannot grow its own root online (`resize2fs: kernel does not support online
resize with sparse_super2`), so hako grows the disk on the host before boot.
Neither command shrinks a disk. Do not run `commit resize` while a session
that will commit to the same name is open, because that session replaces the
commit when it exits.

## For agents and scripts

```bash
hako run --json --timeout 60 -- /bin/sh -c 'echo out; echo err >&2; exit 2'
HAKO_TRACE=1 hako run -- /bin/true      # phase timings to stderr, for debugging hangs
hako run --verbose -- /bin/true         # framework debug logs
```

## MCP server

```bash
claude mcp add hako -- hako mcp
claude mcp add hako -- hako mcp --image python:3.12-alpine --mount "$PWD:/work"
claude mcp add hako -- hako mcp --allow-network --allow-mount-under "$HOME/src"
```

The server refuses network, uncached images and extra mounts unless it starts
with `--allow-network`, `--allow-pull`, or `--allow-mount-under` / `--allow-mounts`.
See `hako mcp --help` for the limits it enforces.

## Benchmark

```bash
hako bench --execs 20                   # expected boot ~300 ms, exec ~10 ms
hako bench --lean --execs 50 --json
hako bench --kernel /path/to/vmlinux --kernel-arg quiet
```
