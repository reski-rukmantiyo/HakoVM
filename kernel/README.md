# Guest kernel

HakoVM boots every guest on one Linux kernel, `~/.hako/kernel/vmlinux-arm64`,
which `hako setup` downloads from this repository's `kernel-*` release.

| File | What it is |
|---|---|
| `VERSION` | Upstream Linux version (6.18 LTS line), optional source hash pin, HakoVM revision |
| `config-arm64.base` | The config of the kernel HakoVM shipped before (Apple Containerization's 6.18.5 build), unchanged |
| `hako.config` | HakoVM's changes, as a Kconfig fragment with a reason for each |
| `build.sh` | Download, verify the kernel.org signature, merge, check, build |

## Build

```bash
make kernel                     # on a Mac, in a Linux container: kernel/dist/vmlinux-arm64
kernel/build.sh out/            # on arm64 Linux with the build tools installed
hako run --kernel kernel/dist/vmlinux-arm64 -- uname -r
```

`build.sh` fails if any option in `hako.config` did not take effect after
`make olddefconfig`, and fixes the build time, user and host, so the same
inputs give the same bytes. CI (`.github/workflows/kernel.yml`) builds twice and
compares.

## Release

1. Change `VERSION` or `hako.config` in a pull request. CI builds it.
2. After merge, tag `kernel-<LINUX_VERSION>-<HAKO_REV>` (for example
   `kernel-6.18.64-hako1`) and push the tag. The workflow publishes
   `vmlinux-arm64`, its `.sha256`, the final `config-arm64`, the build inputs and
   a build attestation.
3. Point `Env.kernelURL` and `Env.kernelSHA256` at the new release.

Old releases stay published so older `hako` binaries keep working.

## Checking a guest

```bash
hako run -- sh -c 'uname -r; zcat /proc/config.gz | grep -E "BPF_JIT=|PREEMPT_LAZY|LRU_GEN=|PSI=|LANDLOCK|DEBUG_INFO_BTF="; cat /sys/kernel/security/lsm; cat /proc/pressure/memory; grep -c ce /proc/crypto'
```

## Licence

The kernel is Linux, GPL-2.0. `config-arm64.base` derives from
apple/containerization `kernel/config-arm64` (Apache-2.0). Each release links
the exact upstream source and ships the config and build script used.
