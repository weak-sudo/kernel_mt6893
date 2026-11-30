#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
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
    [[ -d "$KP_DIR/.git" ]] && return 0
    rm -rf "$KP_DIR"
    git init --quiet "$KP_DIR"
    git -C "$KP_DIR" remote add origin "$KP_REPO"
    git -C "$KP_DIR" fetch --depth=1 origin "$KP_REF"
    git -C "$KP_DIR" checkout --quiet --detach FETCH_HEAD
}

build_tools() {
    : "${KP_TARGET_COMPILE:?KP_TARGET_COMPILE must point at the aarch64-none-elf- prefix}"
    fetch_kpatch_next

    # kpimg is a freestanding aarch64 blob: needs the bare-metal toolchain.
    ( cd "$KP_DIR/kernel" && make -j"$(nproc)" )
    install -m644 "$KP_DIR/kernel/kpimg"     "$KP_DIR/kpimg"
    install -m644 "$KP_DIR/kernel/kpimg.elf" "$KP_DIR/kpimg.elf"
    ( cd "$KP_DIR/kernel" && make clean )

    # make hdr copies uapi headers, version and preset.h into tools/ and user/.
    ( cd "$KP_DIR/kernel" && TARGET_COMPILE=placeholder make hdr )
    ( cd "$KP_DIR/tools" && mkdir -p build && cd build &&
      cmake -DCMAKE_BUILD_TYPE=Release .. >/dev/null && make -j"$(nproc)" )
    ( cd "$KP_DIR/user" && mkdir -p build && cd build &&
      cmake -DCMAKE_BUILD_TYPE=Release .. >/dev/null && make -j"$(nproc)" )
    install -m755 "$KP_DIR/tools/build/kptools" "$KP_DIR/kptools"
    install -m755 "$KP_DIR/user/build/kpatch"   "$KP_DIR/kpatch"

    for demo in hello inlinehook syscallhook; do
        local dir="$KP_DIR/kpms/demo-$demo"
        [[ -d "$dir" ]] || continue
        ( cd "$dir" && TARGET_COMPILE="$KP_TARGET_COMPILE" make -j"$(nproc)" )
        install -m644 "$dir/$demo.kpm" "$KP_DIR/$demo.kpm"
    done

    "$KP_DIR/kptools" -v -k "$KP_DIR/kpimg"
}

patch_image() {
    local image=$1 outdir=$2
    local kptools="$KP_DIR/kptools"
    local kpimg="$KP_DIR/kpimg"
    local kpatch="$KP_DIR/kpatch"

    mkdir -p "$outdir"

    # kptools always wants a raw Image, so unwrap gzip payloads first.
    # Detect by magic bytes rather than relying on the file(1) utility.
    if [[ "$(head -c2 "$image" | od -An -tx1 | tr -d ' \n')" == "1f8b" ]]; then
        gzip -dc "$image" > "$outdir/Image.raw"
        printf 'decompressed gzip payload\n'
    else
        cp "$image" "$outdir/Image.raw"
    fi

    local dumped
    dumped=$("$kptools" -d -i "$outdir/Image.raw" 2>/dev/null | wc -l)
    printf 'kallsyms entries: %s\n' "$dumped"
    if (( dumped < 100000 )); then
        printf 'kallsyms table far too small (%s); CONFIG_KALLSYMS_ALL is not active\n' "$dumped" >&2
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
