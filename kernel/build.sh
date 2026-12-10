#!/usr/bin/env bash
# Build the HakoVM guest kernel reproducibly.
#
#   kernel/build.sh OUT_DIR
#
# Needs: an arm64 Linux host (or aarch64-linux-gnu- cross tools), build tools
# (gcc make bc bison flex libelf-dev libssl-dev dwarves cpio python3), curl,
# xz and gpg. GitHub runs it in .github/workflows/kernel.yml; `make kernel`
# runs it in a Linux container on a Mac.
#
# Writes OUT_DIR/vmlinux-arm64, OUT_DIR/vmlinux-arm64.sha256 and
# OUT_DIR/config-arm64 (the final .config).
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
out=$(mkdir -p "${1:?usage: build.sh OUT_DIR}" && cd "$1" && pwd)
# shellcheck source=/dev/null
source <(grep -E '^[A-Z_]+=' "$here/VERSION")
: "${LINUX_VERSION:?} ${HAKO_REV:?}"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cache=${KERNEL_CACHE:-$here/.cache}
mkdir -p "$cache"

# --- Source: download, verify the kernel.org signature, check the pin -----
tarball="linux-$LINUX_VERSION.tar.xz"
base="https://cdn.kernel.org/pub/linux/kernel/v${LINUX_VERSION%%.*}.x"
[ -f "$cache/$tarball" ] || curl -fsSL -o "$cache/$tarball" "$base/$tarball"
[ -f "$cache/linux-$LINUX_VERSION.tar.sign" ] || curl -fsSL -o "$cache/linux-$LINUX_VERSION.tar.sign" "$base/linux-$LINUX_VERSION.tar.sign"

# Stable releases are signed by Greg Kroah-Hartman, mainline by Linus Torvalds.
# Keys come from kernel.org's WKD; only these two fingerprints are trusted.
trusted="647F28654894E3BD457199BE38DBBDC86092693E ABAF11C65A2970B130ABE3C479BE3E4300411886"
export GNUPGHOME="$work/gnupg"; mkdir -m 700 "$GNUPGHOME"
gpg --batch --quiet --auto-key-locate clear,wkd --locate-keys gregkh@kernel.org torvalds@kernel.org >/dev/null
# shellcheck disable=SC2086
gpg --batch --export $trusted > "$work/trusted.gpg"
xz -dc "$cache/$tarball" | gpgv --keyring "$work/trusted.gpg" "$cache/linux-$LINUX_VERSION.tar.sign" -
got=$(sha256sum "$cache/$tarball" | cut -d' ' -f1)
if [ -n "${LINUX_SHA256:-}" ]; then
  [ "$got" = "$LINUX_SHA256" ] || { echo "source hash mismatch: got $got, VERSION pins $LINUX_SHA256" >&2; exit 1; }
else
  echo "note: signature verified; pin it with LINUX_SHA256=$got in kernel/VERSION"
fi

# --- Config: base + fragment, then prove every fragment line survived ------
src="$work/linux"; mkdir "$src"
tar -xf "$cache/$tarball" -C "$src" --strip-components=1
make_args=(ARCH=arm64)
[ "$(uname -m)" = aarch64 ] || make_args+=(CROSS_COMPILE=aarch64-linux-gnu-)
cp "$here/config-arm64.base" "$src/.config"
(cd "$src" && KCONFIG_CONFIG=.config scripts/kconfig/merge_config.sh -m -O . .config "$here/hako.config" >/dev/null)
make -C "$src" -s "${make_args[@]}" olddefconfig

missing=0
while IFS= read -r line; do
  case "$line" in
    CONFIG_*=*) grep -qxF -- "$line" "$src/.config" || { echo "dropped by Kconfig: $line" >&2; missing=1; } ;;
    "# CONFIG_"*" is not set") sym=${line#\# }; sym=${sym%% *}
      ! grep -q "^$sym=" "$src/.config" || { echo "still enabled: $sym" >&2; missing=1; } ;;
  esac
done < "$here/hako.config"
[ "$missing" = 0 ] || { echo "hako.config does not apply cleanly to $LINUX_VERSION" >&2; exit 1; }

# --- Build: fixed identity and time so two builds give the same bytes ------
epoch=$(tar -tvJf "$cache/$tarball" --full-time 2>/dev/null | awk 'NR==1{print $4" "$5}')
export SOURCE_DATE_EPOCH=$(date -ud "$epoch" +%s)
export KBUILD_BUILD_TIMESTAMP="$(date -ud "@$SOURCE_DATE_EPOCH")"
export KBUILD_BUILD_USER=hako KBUILD_BUILD_HOST=hakovm KBUILD_BUILD_VERSION=1
make -C "$src" -s "${make_args[@]}" -j"$(nproc)" LOCALVERSION="-$HAKO_REV" Image

cp "$src/arch/arm64/boot/Image" "$out/vmlinux-arm64"
cp "$src/.config" "$out/config-arm64"
(cd "$out" && sha256sum vmlinux-arm64 > vmlinux-arm64.sha256)
echo "built $(make -C "$src" -s "${make_args[@]}" LOCALVERSION="-$HAKO_REV" kernelrelease): $(cut -d' ' -f1 "$out/vmlinux-arm64.sha256")"
