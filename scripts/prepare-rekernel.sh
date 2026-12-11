#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# Apply Sakion-Team/Re-Kernel to this 4.14 kernel tree and verify the result.
#
# Usage: prepare-rekernel.sh <apply|verify>
# Must run from the kernel source root.
set -euo pipefail

REKERNEL_REF=${REKERNEL_REF:-11.7}
REKERNEL_REPO=${REKERNEL_REPO:-https://github.com/Sakion-Team/Re-Kernel}
REKERNEL_MIRROR=${REKERNEL_MIRROR:-$PWD/.rekernel}

fetch_rekernel() {
    rm -rf "$REKERNEL_MIRROR"
    git init --quiet "$REKERNEL_MIRROR"
    git -C "$REKERNEL_MIRROR" remote add origin "$REKERNEL_REPO"
    git -C "$REKERNEL_MIRROR" fetch --depth=1 origin "$REKERNEL_REF"
    git -C "$REKERNEL_MIRROR" checkout --quiet --detach FETCH_HEAD
    test -f "$REKERNEL_MIRROR/Integrate/patches.sh"
}

# patches.sh appends helpers that only exist in kernels newer than 4.14:
#  - TF_UPDATE_TXN lives in binder_internal.h from 5.x onwards.
#  - proc->outstanding_txns accounting was introduced in 5.4.
#  - binder_release_entire_buffer only exists on 5.x trees.
# This tree has a binder_buffer->pid field, so that comparison stays.
post_fixups() {
    local hdr=drivers/android/binder_internal.h

    if ! grep -q 'TF_UPDATE_TXN' "$hdr" drivers/android/binder.h 2>/dev/null; then
        printf '\n/* Re:Kernel: backported from 5.x, required by the hooked code. */\n#ifndef TF_UPDATE_TXN\n#define TF_UPDATE_TXN 0x00000004\n#endif\n' \
            >> "$hdr"
        printf 'added TF_UPDATE_TXN to %s\n' "$hdr"
    fi

    if ! grep -q 'proc->outstanding_txns++' drivers/android/binder.c; then
        sed -i '/proc->outstanding_txns--;/d' drivers/android/binder.c
        printf 'removed outstanding_txns-- (no accounting in 4.14)\n'
    fi

    if ! grep -q 'static inline void binder_release_entire_buffer' drivers/android/binder.c; then
        sed -i 's/binder_release_entire_buffer(proc, NULL, buffer, false);/binder_transaction_buffer_release(proc, buffer, NULL);/' \
            drivers/android/binder.c
        printf 'rewrote binder_release_entire_buffer -> binder_transaction_buffer_release\n'
    fi

    # 4.14 needs jobctl.h for JOBCTL_TRAP_FREEZE; this tree defines it there.
    if ! grep -q 'include <linux/sched/jobctl.h>' drivers/rekernel/rekernel.h; then
        sed -i '/#include <linux\/types.h>/a #include <linux/sched/jobctl.h>' \
            drivers/rekernel/rekernel.h
        printf 'added jobctl.h include\n'
    fi

    # patches.sh only touches arch/arm64/configs/defconfig, which this tree
    # never builds. Mirror the switch into every device defconfig so the
    # board builds actually carry CONFIG_REKERNEL=y.
    local cfg
    for cfg in arch/arm64/configs/chopin_defconfig arch/arm64/configs/ares_defconfig; do
        [[ -f "$cfg" ]] || continue
        grep -q '^CONFIG_REKERNEL=y' "$cfg" && continue
        printf '\nCONFIG_REKERNEL=y\nCONFIG_REKERNEL_NETWORK=n\n' >> "$cfg"
        printf 'enabled CONFIG_REKERNEL in %s\n' "$cfg"
    done
}

# Some vendor trees (including this chopin fork) ship an older network-only
# Re:Kernel copy under drivers/net/rekernel. Building it next to the upstream
# integration duplicates rekernel_report; drop it only on the apply path so a
# stock build keeps whatever rekernel the tree already carries.
drop_vendored_rekernel() {
    local dropped=0

    if [[ -d drivers/net/rekernel ]]; then
        rm -rf drivers/net/rekernel
        dropped=1
    fi
    if [[ -f drivers/net/Kconfig ]]; then
        sed -i '/^[[:space:]]*source "drivers\/net\/rekernel\/Kconfig"/d' drivers/net/Kconfig
    fi
    if [[ -f drivers/net/Makefile ]]; then
        sed -i '/^[[:space:]]*obj-\$(CONFIG_REKERNEL)[[:space:]]*+=[[:space:]]*rekernel\/[[:space:]]*$/d' \
            drivers/net/Makefile
    fi

    if (( dropped )); then
        printf 'dropped vendored drivers/net/rekernel (superseded by Re:Kernel %s)\n' \
            "$REKERNEL_REF"
    fi
}

verify_patch() {
    local fail=0

    check() {
        local what=$1 file=$2 pattern=$3
        if grep -q -- "$pattern" "$file"; then
            printf 'ok   %s\n' "$what"
        else
            printf 'FAIL %s (%s missing in %s)\n' "$what" "$pattern" "$file"
            fail=1
        fi
    }
    expect_eq() {
        local what=$1 got=$2 want=$3
        if [[ "$got" == "$want" ]]; then
            printf 'ok   %s (%s)\n' "$what" "$got"
        else
            printf 'FAIL %s: expected %s, got %s\n' "$what" "$want" "$got"
            fail=1
        fi
    }

    check "rekernel.c copied"        drivers/rekernel/rekernel.c  'rekernel_report'
    check "drivers/Kconfig wired"    drivers/Kconfig              'drivers/rekernel/Kconfig'
    check "drivers/Makefile wired"   drivers/Makefile             'obj-$(CONFIG_REKERNEL) += rekernel/'
    check "binder include injected"  drivers/android/binder.c     '../rekernel/rekernel.h'
    check "binder hook installed"    drivers/android/binder.c     'rekernel_binder_transaction(reply, t, target_node, tr);'
    check "signal hook installed"    kernel/signal.c              'rekernel_report(SIGNAL'
    check "jobctl.h included"        drivers/rekernel/rekernel.h  'linux/sched/jobctl.h'
    check "TF_UPDATE_TXN defined"    drivers/android/binder_internal.h 'define TF_UPDATE_TXN'
    check "chopin defconfig"         arch/arm64/configs/chopin_defconfig 'CONFIG_REKERNEL=y'
    check "ares defconfig"           arch/arm64/configs/ares_defconfig   'CONFIG_REKERNEL=y'

    expect_eq "signal.c insert count" "$(grep -c 'rekernel_report(SIGNAL' kernel/signal.c)" 1
    expect_eq "binder.c hook count"   "$(grep -c 'rekernel_binder_transaction(reply, t, target_node, tr);' drivers/android/binder.c)" 1
    expect_eq "outstanding_txns refs" "$(grep -c 'proc->outstanding_txns' drivers/android/binder.c || true)" 0

    if [[ $fail -ne 0 ]]; then
        printf 'Re:Kernel verification failed\n' >&2
        return 1
    fi
    printf 'Re:Kernel verification passed\n'
}

case "${1:-}" in
    apply)
        drop_vendored_rekernel
        fetch_rekernel
        bash "$REKERNEL_MIRROR/Integrate/patches.sh"
        post_fixups
        ;;
    verify) verify_patch ;;
    *)
        printf 'Usage: %s {apply|verify}\n' "$0" >&2
        exit 2
        ;;
esac