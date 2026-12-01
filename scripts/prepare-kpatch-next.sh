#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-only
# Build KPatch-Next components and inject kpimg into the built kernel Image.
#
# Usage:
#   KP_TARGET_COMPILE=/path/aarch64-none-elf- prepare-kpatch-next.sh build-tools
#   prepare-kpatch-next.sh patch-image <image> <outdir>
set -euo pipefail

KP_REF=${KP_REF:-main}
KP_REPO=${KP_REPO:-https://github.com/KernelSU-Next/KPatch-Next}
KP_DIR=${KP_DIR:-$PWD/.kpatch-next}
KP_TARGET_COMPILE=${KP_TARGET_COMPILE:-}
KPMS=${KPMS:-}

fetch_kpatch_next() {
    # Reuse the checkout only when it matches the requested ref, otherwise a
    # changed KP_REF would silently keep building the old source.
    local stamp="$KP_DIR/.kp_stamp"
    if [[ -d "$KP_DIR/.git" && -f "$stamp" && "$(cat "$stamp")" == "$KP_REF" ]]; then
        return 0
    fi
    local tmp="$KP_DIR.new"
    rm -rf "$tmp"
    git init --quiet "$tmp"
    git -C "$tmp" remote add origin "$KP_REPO"
    git -C "$tmp" fetch --depth=1 origin "$KP_REF"
    git -C "$tmp" checkout --quiet --detach FETCH_HEAD
    printf '%s' "$KP_REF" > "$tmp/.kp_stamp"
    rm -rf "$KP_DIR"
    mv "$tmp" "$KP_DIR"
}

build_tools() {
    : "${KP_TARGET_COMPILE:?KP_TARGET_COMPILE must point at the aarch64-none-elf- prefix}"
    fetch_kpatch_next

    # KPatch-Next's kernel Makefile hard-errors when TARGET_COMPILE is unset,
    # and it checks this for every goal (including clean), so export it once.
    export TARGET_COMPILE="$KP_TARGET_COMPILE"

    # kpimg is a freestanding aarch64 blob: needs the bare-metal toolchain.
    ( cd "$KP_DIR/kernel" && make -j"$(nproc)" )
    install -m644 "$KP_DIR/kernel/kpimg"     "$KP_DIR/kpimg"
    install -m644 "$KP_DIR/kernel/kpimg.elf" "$KP_DIR/kpimg.elf"
    ( cd "$KP_DIR/kernel" && make clean )

    # make hdr copies uapi headers, version and preset.h into tools/ and user/.
    ( cd "$KP_DIR/kernel" && make hdr )

    # Upstream user/CMakeLists.txt hardcodes lld-only link flags
    # ("-Wl,-icf=safe,--lto-O3"). GitHub's host linker is GNU ld, which
    # rejects them, so strip the quoting-preserved option before building.
    local cmk="$KP_DIR/user/CMakeLists.txt"
    if grep -q -- '"-Wl,-icf=safe,--lto-O3"' "$cmk"; then
        sed -i 's/"-Wl,-icf=safe,--lto-O3" //' "$cmk"
        printf 'stripped lld-only link flags from user/CMakeLists.txt\n'
    fi
    if grep -q -- '"-Wl,-icf=safe,--lto-O3"' "$cmk"; then
        printf 'failed to strip lld-only link flags from %s\n' "$cmk" >&2
        return 1
    fi
    ( cd "$KP_DIR/tools" && mkdir -p build && cd build &&
      cmake -DCMAKE_BUILD_TYPE=Release .. >/dev/null && make -j"$(nproc)" )
    # Upstream user/ sources rely on transitive system headers that newer
    # glibc/GCC no longer pull in (uid_t, uint32_t, syscall), so force them.
    ( cd "$KP_DIR/user" && mkdir -p build && cd build &&
      cmake -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_C_FLAGS="-include sys/types.h -include unistd.h -include stdint.h -include stdlib.h -include string.h" \
        .. >/dev/null && make -j"$(nproc)" )
    install -m755 "$KP_DIR/tools/build/kptools" "$KP_DIR/kptools"
    install -m755 "$KP_DIR/user/build/kpatch"   "$KP_DIR/kpatch"

    for demo in hello inlinehook syscallhook; do
        local dir="$KP_DIR/kpms/demo-$demo"
        [[ -d "$dir" ]] || continue
        ( cd "$dir" && TARGET_COMPILE="$KP_TARGET_COMPILE" make -j"$(nproc)" )
        install -m644 "$dir/$demo.kpm" "$KP_DIR/$demo.kpm"
    done

    # Informational only: a version read failure must not abort the build.
    "$KP_DIR/kptools" -v -k "$KP_DIR/kpimg" ||
        printf 'warning: kptools could not read kpimg (non-fatal)\n' >&2
}

patch_image() {
    local image=$1 outdir=$2
    local kptools="$KP_DIR/kptools"
    local kpimg="$KP_DIR/kpimg"
    local kpatch="$KP_DIR/kpatch"

    mkdir -p "$outdir"

    # Image.gz-dtb is gzip(Image) followed by an appended DTB blob. gzip -dc
    # silently drops that DTB (exit code 2, "trailing garbage ignored"), so
    # split the stream precisely and keep the tail for re-appending later.
    if [[ "$(head -c2 "$image" | od -An -tx1 | tr -d ' \n')" == "1f8b" ]]; then
        python3 - "$image" "$outdir" <<'SPLITPY'
import sys, zlib, os
src, outdir = sys.argv[1], sys.argv[2]
data = open(src, 'rb').read()
d = zlib.decompressobj(16 + zlib.MAX_WBITS)
img = d.decompress(data)
consumed = len(data) - len(d.unused_data)
open(os.path.join(outdir, 'Image.raw'), 'wb').write(img)
tail = data[consumed:]
with open(os.path.join(outdir, 'dtb.tail'), 'wb') as f:
    f.write(tail)
print('split: image=%d bytes, dtb=%d bytes' % (len(img), len(tail)))
SPLITPY
    else
        cp "$image" "$outdir/Image.raw"
        : > "$outdir/dtb.tail"
        printf 'input is not gzip, using image as-is\n'
    fi

    # Keep kptools diagnostics visible: a silent failure here is impossible
    # to debug from CI logs.
    local dump_log="$outdir/kptools-dump.log"
    "$kptools" -d -i "$outdir/Image.raw" > "$dump_log" 2>&1 || true
    local dumped
    dumped=$(wc -l < "$dump_log")
    printf 'kallsyms entries: %s\n' "$dumped"
    if (( dumped < 100000 )); then
        printf 'kallsyms table far too small (%s); CONFIG_KALLSYMS_ALL is not active\n' "$dumped" >&2
        printf 'kptools output follows:\n' >&2
        tail -20 "$dump_log" >&2
        return 1
    fi

    local args=(-p -i "$outdir/Image.raw" -k "$kpimg" -K "$kpatch" -o "$outdir/Image.kpatch")
    local -a names=()
    if [[ -n "$KPMS" ]]; then
        IFS=',' read -r -a names <<< "$KPMS"
    fi
    for name in "${names[@]}"; do
        local kpm="$KP_DIR/$name.kpm"
        if [[ -f "$kpm" ]]; then
            args+=(-M "$kpm" -T kpm -N "$name")
            printf 'embed kpm %s\n' "$name"
        else
            printf 'kpm %s not found, skipping\n' "$name" >&2
        fi
    done

    "$kptools" "${args[@]}"
    "$kptools" -l -i "$outdir/Image.kpatch" | tee "$outdir/kpatch-info.txt"
    gzip -9fc "$outdir/Image.kpatch" > "$outdir/Image.kpatch.gz"
    if [[ -s "$outdir/dtb.tail" ]]; then
        cat "$outdir/Image.kpatch.gz" "$outdir/dtb.tail" > "$outdir/Image.kpatch.gz-dtb"
        printf 're-appended %s bytes of DTB\n' "$(stat -c%s "$outdir/dtb.tail")"
    fi
    printf 'patched image: %s\n' "$outdir/Image.kpatch"
}

case "${1:-}" in
    build-tools) build_tools ;;
    patch-image)
        shift
        [[ $# -eq 2 ]] || { printf 'patch-image needs <image> <outdir>\n' >&2; exit 2; }
        patch_image "$1" "$2"
        ;;
    *)
        printf 'Usage: %s {build-tools|patch-image <image> <outdir>}\n' "$0" >&2
        exit 2
        ;;
esac
