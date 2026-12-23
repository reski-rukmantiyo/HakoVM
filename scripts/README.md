# install_security_tools.sh

Single-file installer for a pentest / recon / reverse-engineering / cloud-security
toolset. One command, works on macOS and Linux.

## Install (one-liner)

```bash
curl -fsSL https://gist.github.com/reski-rukmantiyo/01e690e77cce38158b49c7d7cda2dc3e/raw/install_security_tools.sh | bash
```

Options (prepend to the command):

```bash
SKIP_CHROME=1   # skip Google Chrome / Chromium / chromedriver
DRY_RUN=1       # preview every action, change nothing
```

Example:

```bash
curl -fsSL https://gist.github.com/reski-rukmantiyo/01e690e77cce38158b49c7d7cda2dc3e/raw/install_security_tools.sh | SKIP_CHROME=1 bash
```

## Supported platforms

| Platform | Package manager |
|---|---|
| macOS (Apple Silicon / Intel) | Homebrew (auto-installed if missing) |
| Debian / Ubuntu | apt |
| Fedora | dnf |
| Arch | pacman |
| openSUSE | zypper |

The script is **idempotent** — re-run it any time; already-installed tools are
skipped. Individual failures never abort the run; a summary of failed tools is
printed at the end.

## What gets installed

### Network & Reconnaissance
nmap, masscan, rustscan, amass, subfinder, nuclei, katana, httpx, dalfox,
fierce, dnsenum, theHarvester, netexec (successor of crackmapexec),
enum4linux-ng, autorecon (Linux), responder (Linux)

### Web Application Security
gobuster, ffuf, feroxbuster, dirb, dirsearch, nikto, sqlmap, wpscan, arjun,
paramspider, wafw00f

### Password & Authentication
hydra, john (jumbo), hashcat, medusa, patator, evil-winrm, hash-identifier,
ophcrack (Linux)

### Binary Analysis & Reverse Engineering
gdb, radare2, binwalk, ghidra, checksec, binutils (strings/objdump),
volatility3, foremost, steghide, exiftool

### Cloud / Kubernetes / Container Security
prowler, scout-suite, trivy, kube-hunter, kube-bench, docker-bench-security

### Browser (for browser agents)
Google Chrome + Chromium + chromedriver (macOS: `brew install --cask`;
Linux: official Google apt repo + chromium-chromedriver)

## How tools are installed (per tool, in order)

1. Skip if the binary is already on `PATH`
2. Native package: `brew` / `apt` / `dnf` / `pacman` / `zypper`
3. Fallbacks: `go install` (ProjectDiscovery tools), `pipx`/`pip --user`
   (Python tools), `gem` (wpscan, evil-winrm), `cargo` (feroxbuster),
   `git clone` + symlink (fierce, dnsenum, enum4linux-ng, hash-identifier,
   paramspider, docker-bench-security, ...), GitHub release binary download
   (rustscan, ghidra, feroxbuster .deb)

Tools cloned from git live in `~/.local/share/security-tools/` and are
symlinked into `~/.local/bin/`.

## After installing

Make sure `~/.local/bin` is on your PATH:

```bash
export PATH="$HOME/.local/bin:$PATH"
```

Add that line to `~/.bashrc` or `~/.zshrc` to make it permanent.

## Notes & known limitations

- **crackmapexec** is superseded by **netexec** (installed instead).
- **responder**, **ophcrack**, **autorecon**, **dirb** are Linux-focused and
  skipped on macOS.
- **ghidra** needs a JDK 17+: on Linux `sudo apt install openjdk-21-jre-headless`.
- **hashcat** on macOS needs no extra drivers; on Linux the AMD/NVIDIA/Intel
  drivers for your GPU are required for OpenCL/CUDA acceleration.
- **chromedriver**: Chrome 115+ ships a matching driver automatically
  (`--browser` mode); the separate chromedriver package is a fallback.
- Python tools use `pipx` when available (isolated venvs); otherwise
  `pip install --user` with a `--break-system-packages` fallback for PEP 668
  distros (Ubuntu 23.04+, Debian 12+).
- The script is safe to pipe into `bash`: it never reads stdin, and `sudo`
  password prompts go through the tty.
- macOS compatibility: tested against the system bash 3.2 as well as
  Homebrew bash.

## Exit codes

- `0` — every tool installed or already present
- `1` — at least one tool failed (listed in the summary)
