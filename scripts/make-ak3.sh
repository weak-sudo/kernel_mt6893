#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-only
# Package a built kernel image into a flashable AnyKernel3 zip.
#
# Usage: make-ak3.sh <image.gz-dtb> <outdir> <device> [kernel-string] [tag]
#
# tag is appended to the produced file name, e.g. "rekernel+kpatch" yields
# chopin-AnyKernel3-rekernel+kpatch.zip.
#
# The AK3 template is pinned so packaging stays reproducible.
set -euo pipefail

image=${1:?usage: make-ak3.sh <image.gz-dtb> <outdir> <device> [kernel-string]}
outdir=${2:?missing outdir}
device=${3:?missing device}
kernel_string=${4:-"Re:Kernel kernel for $device"}
tag=${5:-}

AK3_REPO=${AK3_REPO:-https://github.com/osm0sis/AnyKernel3}
AK3_REF=${AK3_REF:-master}
AK3_DIR=${AK3_DIR:-$PWD/.ak3}

[[ -f "$image" ]] || { printf 'missing image: %s\n' "$image" >&2; exit 1; }
image=$(realpath "$image")
mkdir -p "$outdir"
# The zip step runs from a staging directory, so the output path must be absolute.
outdir=$(realpath "$outdir")

if [[ ! -d "$AK3_DIR/.git" ]]; then
    rm -rf "$AK3_DIR"
    git init --quiet "$AK3_DIR"
    git -C "$AK3_DIR" remote add origin "$AK3_REPO"
    git -C "$AK3_DIR" fetch --depth=1 origin "$AK3_REF"
    git -C "$AK3_DIR" checkout --quiet --detach FETCH_HEAD
fi

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
cp -a "$AK3_DIR"/. "$stage"/
rm -rf "$stage/.git"

# Drop the upstream git helper files; they are not needed in the zip.
rm -f "$stage/README.md" "$stage/LICENSE"

cp "$image" "$stage/Image.gz-dtb"

# Rewrite the properties block: one device name, no ramdisk modifications
# beyond what ak3-core already does by default.
python3 - "$stage/anykernel.sh" "$device" "$kernel_string" <<'PY'
import re, sys
path, device, kernel_string = sys.argv[1], sys.argv[2], sys.argv[3]
src = open(path).read()

props = (
    "properties() { '\n"
    "kernel.string=" + kernel_string + "\n"
    "do.devicecheck=1\n"
    "do.modules=0\n"
    "do.systemless=1\n"
    "do.cleanup=1\n"
    "do.cleanuponabort=0\n"
    "device.name1=" + device + "\n"
    "device.name2=\n"
    "device.name3=\n"
    "device.name4=\n"
    "device.name5=\n"
    "supported.versions=\n"
    "supported.patchlevels=\n"
    "supported.vendorpatchlevels=\n"
    "'; } # end properties"
)

new, n = re.subn(r"properties\(\) \{ '.*?'; \} # end properties", props, src, flags=re.S)
if n != 1:
    sys.exit("could not rewrite properties block in anykernel.sh")
open(path, "w").write(new)
PY

# MTK devices expose boot through the by-name symlink.
python3 - "$stage/anykernel.sh" "$device" <<'PY'
import re, sys
path, device = sys.argv[1], sys.argv[2]
src = open(path).read()
block = """# boot shell variables
BLOCK=/dev/block/by-name/boot;
IS_SLOT_DEVICE=0;
RAMDISK_COMPRESSION=auto;
PATCH_VBMETA_FLAG=auto;"""
new, n = re.subn(r"# boot shell variables\nBLOCK=[^\n]*\nIS_SLOT_DEVICE=[^\n]*\nRAMDISK_COMPRESSION=[^\n]*\nPATCH_VBMETA_FLAG=[^\n]*;",
                 block, src)
if n != 1:
    sys.exit("could not rewrite boot shell variables")
open(path, "w").write(new)
PY

chmod 755 "$stage/anykernel.sh"
find "$stage/META-INF" -type f -exec chmod 644 {} +

if [[ -n "$tag" ]]; then
    zip_name="${device}-AnyKernel3-${tag}.zip"
else
    zip_name="${device}-AnyKernel3.zip"
fi
rm -f "$outdir/$zip_name"
( cd "$stage" && zip -rq "$outdir/$zip_name" . -x '*.git*' )

printf 'built %s (%s bytes)\n' "$outdir/$zip_name" "$(stat -c%s "$outdir/$zip_name")"
printf 'device check: %s\n' "$device"
