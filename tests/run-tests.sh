#!/bin/bash
# shellcheck disable=SC2016,SC2317,SC2329  # bash -c '...$1' snippets and helpers called through check()
# Unit test harness for bigmount.
# Usage: run-tests.sh {old|new}
# Stubs out blkid, blockdev, lsblk, udevadm, udisksctl, findmnt, mount, umount,
# ntfsfix, modinfo, systemctl.
# Rewrites hardcoded absolute paths to $TESTROOT/... so filesystem stays untouched.

set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(dirname "$HERE")"

VERSION_LABEL="${1:-new}"
case "$VERSION_LABEL" in
    old) SCRIPT_SRC="$HERE/bigmount.old.sh" ;;
    new) SCRIPT_SRC="$REPO/big-mount/usr/bin/bigmount" ;;
    *)   echo "Usage: $0 {old|new}"; exit 2 ;;
esac

PASS=0
FAIL=0
FAILED_TESTS=()

# Safety interlock: every tool that could touch a real disk must resolve to
# its stub. A stub that cannot be executed (e.g. checkout on a noexec mount)
# would otherwise make bash fall back to the real /usr/bin binary.
for tool in blkid blockdev lsblk udevadm udisksctl findmnt mount umount ntfsfix modinfo systemctl; do
    resolved="$(PATH="$HERE/stubs:/usr/bin:/bin" command -v "$tool")"
    if [ "$resolved" != "$HERE/stubs/$tool" ]; then
        echo "run-tests: refusing to run, '$tool' resolves to '$resolved', not the stub" >&2
        exit 2
    fi
done

transform_script() {
    local src="$1" dst="$2" root="$3"
    # Placeholder trick: rewrite /run/media first so later /media rule won't recurse into it.
    sed \
        -e "s|/etc/bigmountall-no|$root/etc/bigmountall-no|g" \
        -e "s|/etc/big-mount.conf|$root/etc/big-mount.conf|g" \
        -e "s|/etc/big-mount.d|$root/etc/big-mount.d|g" \
        -e "s|/var/lib/sddm|$root/var/lib/sddm|g" \
        -e "s|/var/lib/lightdm|$root/var/lib/lightdm|g" \
        -e "s|/var/lib/big-mount|$root/var/lib/big-mount|g" \
        -e "s|/run/media|__RUNMEDIA__|g" \
        -e "s|/run/big-mount|$root/run/big-mount|g" \
        -e "s|/run/lock|$root/run/lock|g" \
        -e "s|/proc/mounts|$root/proc/mounts|g" \
        -e "s|/proc/self/cgroup|$root/proc/self-cgroup|g" \
        -e "s|/run/systemd/system|$root/run/systemd/system|g" \
        -e "s|/sys/block|$root/sys/block|g" \
        -e "s|/mnt|$root/mnt|g" \
        -e "s|/media|$root/media|g" \
        -e "s|__RUNMEDIA__|$root/run/media|g" \
        -e '/# root-check$/s/\[ "\$EUID" -ne 0 \]/[ "${FAKE_EUID:-0}" -ne 0 ]/' \
        "$src" > "$dst"
    chmod +x "$dst"
}

setup_root() {
    local root="$1"
    rm -rf "$root"
    mkdir -p "$root/etc" "$root/mnt" "$root/run/media" "$root/run/lock" "$root/proc" \
             "$root/sys/block" "$root/var/lib/sddm" "$root/var/lib/lightdm" \
             "$root/fake-udisksctl" "$root/fake-udev"
    : > "$root/proc/mounts"
    # Runs as big-mount.service, as at boot
    mkdir -p "$root/run/systemd/system"
    echo "0::/system.slice/big-mount.service" > "$root/proc/self-cgroup"
    : > "$root/systemctl.log"
    : > "$root/mount.log"
    : > "$root/ntfsfix.log"
    : > "$root/udevadm.log"
    : > "$root/udisksctl.log"
    : > "$root/fake-lsblk"
    : > "$root/fake-blkid"
    : > "$root/fake-fstab"
    echo "User=" > "$root/var/lib/sddm/state.conf"
}

run_script() {
    local root="$1"
    shift
    local tmp="$root/bigmount.patched"
    transform_script "$SCRIPT_SRC" "$tmp" "$root"
    env -i TESTROOT="$root" HOME="$HOME" PATH="$HERE/stubs:/usr/bin:/bin" FAKE_EUID="${FAKE_EUID:-0}" LANG="${LANG_UNDER_TEST:-}" \
        MOUNT_FAIL_DEVS="${MOUNT_FAIL_DEVS:-}" MOUNT_RC_RW="${MOUNT_RC_RW:-}" \
        MOUNT_GONE_DEVS="${MOUNT_GONE_DEVS:-}" \
        MOUNT_RC_RO="${MOUNT_RC_RO:-}" MOUNT_FALLBACK_RO="${MOUNT_FALLBACK_RO:-}" \
        MOUNT_FAIL_TYPES="${MOUNT_FAIL_TYPES:-}" MOUNT_RO_TYPES="${MOUNT_RO_TYPES:-}" \
        MOUNT_KILL_DEV="${MOUNT_KILL_DEV:-}" FAKE_NTFS_DRIVER="${FAKE_NTFS_DRIVER:-}" bash "$tmp" "$@"
}

report() {
    local name="$1" cond="$2" status="$3"
    if [ "$status" -eq 0 ]; then
        PASS=$((PASS+1))
        printf "  \033[32m✓\033[0m %s — %s\n" "$name" "$cond"
    else
        FAIL=$((FAIL+1))
        FAILED_TESTS+=("$name: $cond")
        printf "  \033[31m✗\033[0m %s — %s\n" "$name" "$cond"
    fi
}
assert_true()  { "$@"; report "$TEST_NAME" "$ASSERT_MSG" $?; }
assert_false() { "$@"; local rc=$?; [ "$rc" -ne 0 ]; report "$TEST_NAME" "$ASSERT_MSG" $?; }

mount_log_has()    { grep -qF -- "$2" "$1/mount.log"; }
mount_log_grep()   { grep -qE -- "$2" "$1/mount.log"; }

begin() { TEST_NAME="$1"; echo "— $1"; }

# TESTS

test_disabled() {
    begin "disabled-flag"
    local root="$HERE/tmp-disabled"
    setup_root "$root"
    : > "$root/etc/bigmountall-no"
    cat >"$root/fake-blkid" <<'EOF'
/dev/sda1: LABEL="Data" UUID="aaa" TYPE="ext4"
EOF
    echo "sda1 sda" > "$root/fake-lsblk"
    mkdir -p "$root/sys/block/sda"; echo 0 > "$root/sys/block/sda/removable"
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="mount never called"; assert_false test -s "$root/mount.log"
}

test_ext4_label() {
    begin "ext4-with-label"
    local root="$HERE/tmp-ext4-label"
    setup_root "$root"
    cat >"$root/fake-blkid" <<'EOF'
/dev/sda1: LABEL="Data" UUID="aaa" TYPE="ext4"
EOF
    echo "sda1 sda" > "$root/fake-lsblk"
    mkdir -p "$root/sys/block/sda"; echo 0 > "$root/sys/block/sda/removable"
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="mount target = /mnt/Data";   assert_true mount_log_has "$root" "$root/mnt/Data"
    ASSERT_MSG="mount source = /dev/sda1";   assert_true mount_log_has "$root" "/dev/sda1"
    ASSERT_MSG="no ntfsfix";                 assert_false test -s "$root/ntfsfix.log"
    ASSERT_MSG="reverse symlink /mnt/sda1";  assert_true test -L "$root/mnt/sda1"
}

test_no_label() {
    begin "ext4-no-label"
    local root="$HERE/tmp-ext4-nolabel"
    setup_root "$root"
    cat >"$root/fake-blkid" <<'EOF'
/dev/sda1: UUID="aaa" TYPE="ext4"
EOF
    echo "sda1 sda" > "$root/fake-lsblk"
    mkdir -p "$root/sys/block/sda"; echo 0 > "$root/sys/block/sda/removable"
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="mount target = /mnt/sda1"; assert_true mount_log_has "$root" "$root/mnt/sda1"
    ASSERT_MSG="no reverse symlink created when label==partition"; assert_false test -L "$root/mnt/sda1"
}

test_partlabel_fallback() {
    begin "partlabel-fallback"
    local root="$HERE/tmp-partlabel"
    setup_root "$root"
    cat >"$root/fake-blkid" <<'EOF'
/dev/sda1: UUID="aaa" PARTLABEL="GPTName" TYPE="ext4"
EOF
    echo "sda1 sda" > "$root/fake-lsblk"
    mkdir -p "$root/sys/block/sda"; echo 0 > "$root/sys/block/sda/removable"
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="mount target uses PARTLABEL"; assert_true mount_log_has "$root" "$root/mnt/GPTName"
}

test_swap_skipped() {
    begin "swap-skipped"
    local root="$HERE/tmp-swap"
    setup_root "$root"
    cat >"$root/fake-blkid" <<'EOF'
/dev/sda1: LABEL="SWAP" TYPE="swap"
EOF
    echo "sda1 sda" > "$root/fake-lsblk"
    mkdir -p "$root/sys/block/sda"; echo 0 > "$root/sys/block/sda/removable"
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="swap never mounted"; assert_false test -s "$root/mount.log"
}

test_squashfs_skipped() {
    begin "squashfs-skipped"
    local root="$HERE/tmp-squashfs"
    setup_root "$root"
    cat >"$root/fake-blkid" <<'EOF'
/dev/loop0: TYPE="squashfs"
EOF
    echo "loop0 " > "$root/fake-lsblk"
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="squashfs never mounted"; assert_false test -s "$root/mount.log"
}

test_ntfs_mount() {
    begin "ntfs-mount"
    local root="$HERE/tmp-ntfs"
    setup_root "$root"
    cat >"$root/fake-blkid" <<'EOF'
/dev/sdb1: LABEL="Win" TYPE="ntfs"
EOF
    echo "sdb1 sdb" > "$root/fake-lsblk"
    mkdir -p "$root/sys/block/sdb"; echo 0 > "$root/sys/block/sdb/removable"
    run_script "$root" >/dev/null 2>&1
    # ntfsfix sets the dirty bit
    # and resets the journal, so it must never run automatically.
    ASSERT_MSG="ntfsfix never invoked [new-only fix]"; assert_false test -s "$root/ntfsfix.log"
    ASSERT_MSG="mount uses lowntfs-3g type"; assert_true mount_log_grep "$root" "-t[[:space:]]+lowntfs-3g"
    ASSERT_MSG="ntfs options include uid=";  assert_true mount_log_grep "$root" "uid=[0-9]+"
}

test_fat_mount() {
    begin "fat-mount"
    local root="$HERE/tmp-fat"
    setup_root "$root"
    cat >"$root/fake-blkid" <<'EOF'
/dev/sdc1: LABEL="FATDISK" TYPE="vfat"
EOF
    echo "sdc1 sdc" > "$root/fake-lsblk"
    mkdir -p "$root/sys/block/sdc"; echo 0 > "$root/sys/block/sdc/removable"
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="FAT mounted";              assert_true mount_log_has "$root" "$root/mnt/FATDISK"
    # NEW adds uid/gid for FAT (old omits). Bug exposure:
    ASSERT_MSG="FAT mount options include uid= [new-only fix]"; assert_true mount_log_grep "$root" "uid=[0-9]+"
}

test_usb_skipped() {
    begin "usb-skipped"
    local root="$HERE/tmp-usb"
    setup_root "$root"
    cat >"$root/fake-blkid" <<'EOF'
/dev/sdx1: LABEL="Pendrive" TYPE="ext4"
EOF
    echo "sdx1 sdx" > "$root/fake-lsblk"
    mkdir -p "$root/sys/block/sdx"; echo 1 > "$root/sys/block/sdx/removable"
    # both old + new check sysfs removable, should skip
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="USB/removable not mounted"; assert_false test -s "$root/mount.log"
}

test_hintignore_skipped() {
    begin "hintignore-skipped"
    local root="$HERE/tmp-hintignore"
    setup_root "$root"
    cat >"$root/fake-blkid" <<'EOF'
/dev/sdd1: LABEL="Hidden" TYPE="ext4"
EOF
    echo "sdd1 sdd" > "$root/fake-lsblk"
    mkdir -p "$root/sys/block/sdd"; echo 0 > "$root/sys/block/sdd/removable"
    cat > "$root/fake-udisksctl/sdd1" <<'EOF'
  HintIgnore:                true
EOF
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="HintIgnore skip"; assert_false test -s "$root/mount.log"
}

test_idempotent_already_mounted() {
    begin "already-mounted-idempotent"
    local root="$HERE/tmp-already"
    setup_root "$root"
    cat >"$root/fake-blkid" <<'EOF'
/dev/sda1: LABEL="Data" TYPE="ext4"
EOF
    echo "sda1 sda" > "$root/fake-lsblk"
    mkdir -p "$root/sys/block/sda"; echo 0 > "$root/sys/block/sda/removable"
    # pretend already mounted
    echo "/dev/sda1 $root/mnt/Data ext4 rw 0 0" > "$root/proc/mounts"
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="no remount when already mounted"; assert_false test -s "$root/mount.log"
}

test_collision_suffix() {
    begin "label-collision-suffix"
    local root="$HERE/tmp-collision"
    setup_root "$root"
    cat >"$root/fake-blkid" <<'EOF'
/dev/sdb1: LABEL="SameName" TYPE="ext4"
EOF
    echo "sdb1 sdb" > "$root/fake-lsblk"
    mkdir -p "$root/sys/block/sdb"; echo 0 > "$root/sys/block/sdb/removable"
    # another device already holding /mnt/SameName
    mkdir -p "$root/mnt/SameName"
    echo "/dev/sdz9 $root/mnt/SameName ext4 rw 0 0" > "$root/proc/mounts"
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="suffix used on collision"; assert_true mount_log_has "$root" "$root/mnt/SameName1"
}

test_collision_stable_order() {
    begin "label-collision-same-at-every-boot"
    local root order
    for order in sda-first sdb-first; do
        root="$HERE/tmp-collision-$order"
        setup_root "$root"
        if [ "$order" = sda-first ]; then
            printf '%s\n' '/dev/sda1: LABEL="Games" UUID="BBBB" TYPE="ext4"' '/dev/sdb1: LABEL="Games" UUID="AAAA" TYPE="ext4"' > "$root/fake-blkid"
        else
            printf '%s\n' '/dev/sdb1: LABEL="Games" UUID="AAAA" TYPE="ext4"' '/dev/sda1: LABEL="Games" UUID="BBBB" TYPE="ext4"' > "$root/fake-blkid"
        fi
        lsblk_map "$root" "sda1 sda sata" "sdb1 sdb sata"
        disk "$root" sda; disk "$root" sdb
        run_script "$root" >/dev/null 2>&1
        ASSERT_MSG="$order: lower UUID gets the label"; assert_true mount_log_grep "$root" "/dev/sdb1 $root/mnt/Games\$"
        ASSERT_MSG="$order: the other gets the suffix"; assert_true mount_log_grep "$root" "/dev/sda1 $root/mnt/Games1\$"
    done
}

# A boot that finds these volumes, all on internal disks: the mounts and /run
# of the last one are gone, /mnt and /var/lib stay
boot_with() { # ROOT BLKID_LINE...
    local root="$1" line part parts=()
    shift
    for line in "$@"; do
        part="${line%%:*}" part="${part#/dev/}"
        parts+=("$part ${part%[0-9]} sata")
        disk "$root" "${part%[0-9]}"
    done
    lsblk_map "$root" "${parts[@]}"
    printf '%s\n' "$@" > "$root/fake-blkid"
    : > "$root/proc/mounts"; : > "$root/mount.log"; rm -f "$root/run/big-mount/status"
    run_script "$root" > "$root/boot.log" 2>&1
}

test_folder_kept_without_other_disk() {
    begin "folder-kept-while-the-other-disk-is-away"
    local root="$HERE/tmp-folder-away"
    setup_root "$root"
    boot_with "$root" '/dev/sda1: LABEL="Games" UUID="AAAA" TYPE="ext4"' '/dev/sdb1: LABEL="Games" UUID="BBBB" TYPE="ext4"'
    boot_with "$root" '/dev/sda1: LABEL="Games" UUID="BBBB" TYPE="ext4"'
    ASSERT_MSG="the one left stays in Games1"; assert_true mount_log_grep "$root" "/dev/sda1 $root/mnt/Games1\$"
    ASSERT_MSG="nothing is mounted on the folder of the other"; assert_false mounted "$root" "$root/mnt/Games"
    ASSERT_MSG="the plan says the same"; assert_true plan_matches_boot "$root"
    boot_with "$root" '/dev/sda1: LABEL="Games" UUID="BBBB" TYPE="ext4"' '/dev/sdb1: LABEL="Games" UUID="AAAA" TYPE="ext4"'
    ASSERT_MSG="back, the other has its own folder"; assert_true mount_log_grep "$root" "/dev/sdb1 $root/mnt/Games\$"
}

test_folder_of_new_volume() {
    begin "folder-of-a-volume-never-recorded"
    local root="$HERE/tmp-folder-new"
    setup_root "$root"
    boot_with "$root" '/dev/sda1: LABEL="Games" UUID="CCCC" TYPE="ext4"'
    boot_with "$root" '/dev/sda1: LABEL="Games" UUID="CCCC" TYPE="ext4"' '/dev/sdb1: LABEL="Games" UUID="AAAA" TYPE="ext4"'
    ASSERT_MSG="a lower UUID does not take Games"; assert_true mount_log_grep "$root" "/dev/sda1 $root/mnt/Games\$"
    boot_with "$root" '/dev/sda1: LABEL="Games" UUID="CCCC" TYPE="ext4"' '/dev/sdb1: LABEL="Games" UUID="BBBB" TYPE="ext4"'
    ASSERT_MSG="a new volume does not take the number of a disk that is away"; assert_true mount_log_grep "$root" "/dev/sdb1 $root/mnt/Games2\$"
    boot_with "$root" '/dev/sda1: LABEL="Games1" UUID="EEEE" TYPE="ext4"'
    ASSERT_MSG="a new volume labeled Games1 does not take that number either"; assert_true mount_log_grep "$root" "/dev/sda1 $root/mnt/Games11\$"
    boot_with "$root" '/dev/sda1: LABEL="Games" TYPE="ext4"'
    ASSERT_MSG="a volume without a UUID does not take Games"; assert_true mount_log_grep "$root" "/dev/sda1 $root/mnt/Games3\$"
    boot_with "$root" '/dev/sda1: LABEL="Games" UUID="DDDD" TYPE="ext4"'
    ASSERT_MSG="formatted again with the same label: the same folder"; assert_true mount_log_grep "$root" "/dev/sda1 $root/mnt/Games\$"
    boot_with "$root" '/dev/sda1: LABEL="Games" UUID="DDDD" TYPE="ext4"' '/dev/sdb1: LABEL="Games" UUID="CCCC" TYPE="ext4"'
    ASSERT_MSG="and it stays there when the other is back"; assert_true mount_log_grep "$root" "/dev/sda1 $root/mnt/Games\$"
}

test_number_kept_when_lower_is_free() {
    begin "a-number-stays-when-a-lower-one-is-free"
    local root="$HERE/tmp-folder-number"
    local a='LABEL="Games" UUID="AAAA" TYPE="ext4"' b='LABEL="Games" UUID="BBBB" TYPE="ext4"' c='LABEL="Games" UUID="CCCC" TYPE="ext4"'
    setup_root "$root"
    boot_with "$root" "/dev/sda1: $a" "/dev/sdb1: $b" "/dev/sdc1: $c"
    boot_with "$root" '/dev/sdb1: LABEL="Other" UUID="BBBB" TYPE="ext4"' "/dev/sdc1: $c"
    boot_with "$root" "/dev/sdc1: $c"
    ASSERT_MSG="Games2 does not move to Games1"; assert_true mount_log_grep "$root" "/dev/sdc1 $root/mnt/Games2\$"
}

test_folder_of_hostile_uuid() {
    begin "a-uuid-with-a-command-is-neither-recorded-nor-run"
    local root="$HERE/tmp-folder-hostile"
    setup_root "$root"
    boot_with "$root" "/dev/sda1: LABEL=\"Disc\" UUID=\"\$(touch $root/ran)\" TYPE=\"iso9660\""
    ASSERT_MSG="mounted as any other"; assert_true mounted "$root" "$root/mnt/Disc"
    ASSERT_MSG="not recorded"; assert_false test -e "$root/var/lib/big-mount/folders"
    boot_with "$root" '/dev/sda1: LABEL="Disc" UUID="AAAA" TYPE="ext4"'
    ASSERT_MSG="nothing ran when another took its folder"; assert_false test -e "$root/ran"
}

test_folder_and_names() {
    begin "a-name-moves-one-volume-and-no-other"
    local root="$HERE/tmp-folder-names"
    local a='LABEL="Games" UUID="AAAA" TYPE="ext4"' b='LABEL="Games" UUID="BBBB" TYPE="ext4"' c='LABEL="Films" UUID="CCCC" TYPE="ext4"'
    setup_root "$root"
    boot_with "$root" "/dev/sda1: $a" "/dev/sdb1: $b" "/dev/sdc1: $c"
    part_conf "$root" CCCC "NAME=Games1"
    boot_with "$root" "/dev/sdb1: $b" "/dev/sdc1: $c"
    ASSERT_MSG="NAME takes Games1"; assert_true mount_log_grep "$root" "/dev/sdc1 $root/mnt/Games1\$"
    ASSERT_MSG="the one that had it does not take the folder of the disk away"; assert_true mount_log_grep "$root" "/dev/sdb1 $root/mnt/Games2\$"
    boot_with "$root" "/dev/sda1: $a" "/dev/sdb1: $b" "/dev/sdc1: $c"
    part_conf "$root" BBBB "NAME=Games"
    ASSERT_MSG="the plan of the next boot, with a new NAME"; assert_true plan_matches_boot "$root"
    ASSERT_MSG="which takes Games from a disk that is there"; assert_true mount_log_grep "$root" "/dev/sdb1 $root/mnt/Games\$"
    boot_with "$root" "/dev/sdb1: $b"
    boot_with "$root" "/dev/sda1: $a"
    ASSERT_MSG="that disk does not take it back while the other is away"; assert_false mounted "$root" "$root/mnt/Games"
    boot_with "$root" '/dev/sda1: LABEL="Games1" UUID="DDDD" TYPE="ext4"'
    ASSERT_MSG="a new volume does not take the folder of a NAME"; assert_true mount_log_grep "$root" "/dev/sda1 $root/mnt/Games11\$"
}

test_name_lost_while_away() {
    begin "a-disk-whose-plain-name-was-taken-is-still-known"
    local root="$HERE/tmp-folder-name-lost"
    local a='LABEL="Games" UUID="AAAA" TYPE="ext4"' b='LABEL="Games" UUID="BBBB" TYPE="ext4"' c='LABEL="Games" UUID="CCCC" TYPE="ext4"'
    setup_root "$root"
    boot_with "$root" "/dev/sda1: $a" "/dev/sdb1: $b"
    boot_with "$root" "/dev/sdb1: $b" "/dev/sdc1: $c"
    ASSERT_MSG="a new disk takes the plain name"; assert_true mount_log_grep "$root" "/dev/sdc1 $root/mnt/Games\$"
    boot_with "$root" "/dev/sda1: $a" "/dev/sdb1: $b"
    ASSERT_MSG="the disk that lost it does not take it back while the new one is away"; assert_true mount_log_grep "$root" "/dev/sda1 $root/mnt/Games2\$"
    boot_with "$root" "/dev/sda1: $a" "/dev/sdb1: $b" "/dev/sdc1: $c"
    ASSERT_MSG="the new disk is back in its folder"; assert_true mount_log_grep "$root" "/dev/sdc1 $root/mnt/Games\$"
    ASSERT_MSG="and the other keeps the number it got"; assert_true mount_log_grep "$root" "/dev/sda1 $root/mnt/Games2\$"
}

test_number_lost_while_away() {
    begin "a-disk-whose-number-was-taken-is-still-known"
    local root="$HERE/tmp-folder-lost"
    local a='LABEL="Games" UUID="AAAA" TYPE="ext4"' b='LABEL="Games" UUID="BBBB" TYPE="ext4"' c='LABEL="Films" UUID="CCCC" TYPE="ext4"'
    setup_root "$root"
    boot_with "$root" "/dev/sda1: $a" "/dev/sdb1: $b" "/dev/sdc1: $c"
    part_conf "$root" CCCC "NAME=Games1"
    boot_with "$root" "/dev/sda1: $a" "/dev/sdc1: $c"
    boot_with "$root" "/dev/sdb1: $b" "/dev/sdc1: $c"
    ASSERT_MSG="it does not take the folder of the disk away"; assert_true mount_log_grep "$root" "/dev/sdb1 $root/mnt/Games2\$"
    boot_with "$root" "/dev/sda1: $a" "/dev/sdb1: $b" "/dev/sdc1: $c"
    ASSERT_MSG="which has it when it is back"; assert_true mount_log_grep "$root" "/dev/sda1 $root/mnt/Games\$"
}

test_folder_follows_new_label() {
    begin "a-new-label-moves-the-folder"
    local root="$HERE/tmp-folder-renamed"
    setup_root "$root"
    boot_with "$root" '/dev/sda1: LABEL="Data1" UUID="AAAA" TYPE="ext4"'
    boot_with "$root" '/dev/sda1: LABEL="Data" UUID="AAAA" TYPE="ext4"'
    ASSERT_MSG="Data1 to Data"; assert_true mount_log_grep "$root" "/dev/sda1 $root/mnt/Data\$"
}

test_folder_record_file() {
    begin "folder-record-written-only-when-it-changes"
    local root="$HERE/tmp-folder-record"
    local record="$root/var/lib/big-mount/folders"
    local pool=('/dev/sda1: LABEL="Pool" UUID="AAAA" TYPE="btrfs"' '/dev/sdb1: LABEL="Pool" UUID="AAAA" TYPE="btrfs"')
    setup_root "$root"
    printf '%s\n' "${pool[0]}" > "$root/fake-blkid"
    lsblk_map "$root" "sda1 sda sata"; disk "$root" sda
    run_script "$root" --dry-run >/dev/null 2>&1; run_script "$root" --plan >/dev/null 2>&1
    ASSERT_MSG="not by --dry-run or --plan"; assert_false test -e "$record"
    boot_with "$root" "${pool[@]}"
    ASSERT_MSG="Btrfs on two disks: the first folder"; assert_true test "$(<"$record")" = $'AAAA\tPool\tPool'
    ln "$record" "$root/record-before"
    boot_with "$root" "${pool[@]}"
    ASSERT_MSG="an equal boot leaves the file alone"; assert_true test "$record" -ef "$root/record-before"
    [ "$EUID" -eq 0 ] && { echo "  (the rest skipped as root: permissions are not enforced)"; return; }
    rm -r "$root/var/lib/big-mount"; chmod 555 "$root/var/lib"
    boot_with "$root" '/dev/sda1: LABEL="One" UUID="BBBB" TYPE="ext4"' '/dev/sdb1: LABEL="Two" UUID="CCCC" TYPE="ext4"'
    ASSERT_MSG="a record that cannot be written does not stop the mounts"; assert_true mounted "$root" "$root/mnt/Two"
    ASSERT_MSG="  ... and is reported once"; assert_true test "$(grep -c "cannot write" "$root/boot.log")" = 1
    ASSERT_MSG="  ... with no raw error"; assert_false grep -q "mkdir:\|folders.new" "$root/boot.log"
    chmod 755 "$root/var/lib"
}

test_nosuid_everywhere() {
    begin "nosuid-on-every-mount"
    local root="$HERE/tmp-nosuid"
    setup_root "$root"
    printf '%s\n' '/dev/sdb1: LABEL="Win" TYPE="ntfs"' '/dev/sdb2: LABEL="Pen" TYPE="vfat"' \
        '/dev/sdb3: LABEL="Other" TYPE="ext4"' > "$root/fake-blkid"
    lsblk_map "$root" "sdb1 sdb sata" "sdb2 sdb sata" "sdb3 sdb sata"
    disk "$root" sdb
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="three mounts"; assert_true test "$(grep -c '^mount' "$root/mount.log")" -eq 3
    ASSERT_MSG="every mount has nodev,nosuid"; assert_false grep -v -- ',nodev,nosuid,' "$root/mount.log"
}

# Settings: /etc/big-mount.conf and /etc/big-mount.d/<UUID>.conf

part_conf() { mkdir -p "$1/etc/big-mount.d"; printf '%s\n' "${@:3}" > "$1/etc/big-mount.d/$2.conf"; }

test_settings_mount_switch() {
    begin "settings-mount-switch"
    local root="$HERE/tmp-set-mount"
    setup_root "$root"
    printf '%s\n' '/dev/sda1: LABEL="Off" UUID="u-off" TYPE="ext4"' '/dev/sda2: LABEL="On" UUID="u-on" TYPE="ext4"' > "$root/fake-blkid"
    lsblk_map "$root" "sda1 sda sata" "sda2 sda sata"
    disk "$root" sda
    part_conf "$root" u-off "MOUNT = no   # not this one"
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="MOUNT=no: not mounted"; assert_false mount_log_has "$root" "/dev/sda1"
    ASSERT_MSG="others still mounted"; assert_true mounted "$root" "$root/mnt/On"
    setup_root "$root"
    printf '%s\n' '/dev/sda1: LABEL="Off" UUID="u-off" TYPE="ext4"' '/dev/sda2: LABEL="On" UUID="u-on" TYPE="ext4"' > "$root/fake-blkid"
    lsblk_map "$root" "sda1 sda sata" "sda2 sda sata"
    disk "$root" sda
    echo "AUTOMOUNT=no" > "$root/etc/big-mount.conf"
    part_conf "$root" u-on "MOUNT=yes"
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="AUTOMOUNT=no: the others stay off"; assert_false mount_log_has "$root" "/dev/sda1"
    ASSERT_MSG="AUTOMOUNT=no: MOUNT=yes still mounts"; assert_true mounted "$root" "$root/mnt/On"
}

test_settings_name_and_access() {
    begin "settings-name-readonly-nosuid-permissions"
    local root="$HERE/tmp-set-name"
    simple_case "$root" '/dev/sdb1: LABEL="DATA" UUID="38CE9483CE943AD8" TYPE="ntfs"' sdb1 sdb sata 0
    echo "PERMISSIONS=private" > "$root/etc/big-mount.conf"
    part_conf "$root" 38CE9483CE943AD8 "NAME=Meus Jogos" "READONLY=yes" "NOSUID=no" "PERMISSIONS=owner"
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="NAME gives the folder (blanks become _)"; assert_true mounted "$root" "$root/mnt/Meus_Jogos"
    ASSERT_MSG="READONLY: mounted ro"; assert_true mount_log_grep "$root" "lowntfs-3g -o uid=[0-9]+,gid=[0-9]+,ro,"
    ASSERT_MSG="NOSUID=no: nodev only"; assert_true mount_log_grep "$root" ",nodev,nofail,"
    ASSERT_MSG="partition PERMISSIONS over the global"; assert_true mount_log_grep "$root" ",dmask=022,fmask=022,"
    ASSERT_MSG="status: ro by the settings"; assert_true status_has "$root" "ro	readonly-setting"
    simple_case "$root" '/dev/sda1: LABEL="Old" UUID="e4" TYPE="ext4"' sda1 sda sata 0
    part_conf "$root" e4 "READONLY=yes"
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="READONLY ext4: no journal replay (noload)"; assert_true mount_log_grep "$root" "-o noatime,ro,nodev,nosuid,nofail,x-gvfs-show,noload /dev/sda1"
}

test_settings_owner() {
    begin "settings-owner"
    local root="$HERE/tmp-set-owner" out
    simple_case "$root" '/dev/sdb1: LABEL="Win" UUID="AB12" TYPE="vfat"' sdb1 sdb sata 0
    part_conf "$root" AB12 "OWNER=root"
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="OWNER=root: uid=0,gid=0"; assert_true mount_log_grep "$root" "-o uid=0,gid=0,"
    simple_case "$root" '/dev/sdb1: LABEL="Win" UUID="AB12" TYPE="vfat"' sdb1 sdb sata 0
    part_conf "$root" AB12 "OWNER=nosuchuser9"
    out="$(run_script "$root" 2>&1)"
    ASSERT_MSG="unknown owner: warned"; assert_true grep -qF "owner 'nosuchuser9' is not a known account" <<<"$out"
    ASSERT_MSG="unknown owner: still mounted"; assert_true mounted "$root" "$root/mnt/Win"
}

test_ntfs_default_driver() {
    begin "ntfs-default-driver"
    local root="$HERE/tmp-default-driver"
    local kernel="NTFS read-write filesystem driver" line='/dev/sdb1: LABEL="Win" UUID="AB12" TYPE="ntfs"'
    # The kernel driver is there, and still only used when chosen
    simple_case "$root" "$line" sdb1 sdb sata 0
    FAKE_NTFS_DRIVER="$kernel" run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="lowntfs-3g by default"; assert_true mount_log_grep "$root" "^mount -t lowntfs-3g .* /dev/sdb1"
    ASSERT_MSG="  ... never the kernel driver"; assert_false mount_log_grep "$root" "-t ntfs "

    simple_case "$root" "$line" sdb1 sdb sata 0
    echo "NTFS_DRIVER=kernel" > "$root/etc/big-mount.conf"
    FAKE_NTFS_DRIVER="$kernel" MOUNT_RO_TYPES="ntfs" run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="kernel chosen: stays read-only"; assert_false mount_log_has "$root" "lowntfs-3g"
    ASSERT_MSG="kernel chosen: recorded"; assert_true status_has "$root" "ro	ntfs-readonly"
}

test_settings_ntfs_driver() {
    begin "settings-ntfs-driver"
    local root="$HERE/tmp-set-driver" out
    local kernel="NTFS read-write filesystem driver"
    simple_case "$root" '/dev/sdb1: LABEL="Win" UUID="AB12" TYPE="ntfs"' sdb1 sdb sata 0
    part_conf "$root" AB12 "NTFS_DRIVER=ntfs-3g"
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="ntfs-3g"; assert_true mount_log_grep "$root" "^mount -t ntfs-3g -o uid="

    simple_case "$root" '/dev/sdb1: LABEL="Win" UUID="AB12" TYPE="ntfs"' sdb1 sdb sata 0
    echo "NTFS_DRIVER=kernel" > "$root/etc/big-mount.conf"
    part_conf "$root" AB12 "IGNORE_CASE=yes"
    FAKE_NTFS_DRIVER="$kernel" run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="kernel: -i -t ntfs, errors=remount-ro, nocase"; assert_true mount_log_grep "$root" "^mount -i -t ntfs -o uid=.*,nodev,nosuid,nofail,x-gvfs-show,errors=remount-ro,nocase /dev/sdb1"
    ASSERT_MSG="kernel: no lowntfs-3g"; assert_false mount_log_has "$root" "lowntfs-3g"

    simple_case "$root" '/dev/sdb1: LABEL="Win" UUID="AB12" TYPE="ntfs"' sdb1 sdb sata 0
    echo "NTFS_DRIVER=kernel" > "$root/etc/big-mount.conf"
    part_conf "$root" AB12 "IGNORE_CASE=yes"
    FAKE_NTFS_DRIVER="$kernel" MOUNT_FAIL_TYPES="ntfs" run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="kernel refused: lowntfs-3g with ignore_case"; assert_true mount_log_grep "$root" "^mount -t lowntfs-3g -o uid=.*,ignore_case /dev/sdb1"
    ASSERT_MSG="kernel refused: still mounted rw"; assert_true status_has "$root" "rw	-"

    simple_case "$root" '/dev/sdb1: LABEL="Win" UUID="AB12" TYPE="ntfs"' sdb1 sdb sata 0
    echo "NTFS_DRIVER=kernel" > "$root/etc/big-mount.conf"
    FAKE_NTFS_DRIVER="NTFS 1.2/3.x driver" run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="read-only legacy ntfs: lowntfs-3g, never -t ntfs"; assert_false mount_log_grep "$root" "-t ntfs "
    ASSERT_MSG="read-only legacy ntfs: mounted"; assert_true mount_log_grep "$root" "^mount -t lowntfs-3g"

    simple_case "$root" '/dev/sdb1: LABEL="Win" UUID="AB12" TYPE="ntfs"' sdb1 sdb sata 0
    part_conf "$root" AB12 "NTFS_DRIVER=ntfs-3g" "IGNORE_CASE=yes"
    out="$(run_script "$root" 2>&1)"
    ASSERT_MSG="ntfs-3g has no ignore_case: warned"; assert_true grep -qF "ignoring 'IGNORE_CASE=yes'" <<<"$out"
    ASSERT_MSG="ntfs-3g has no ignore_case: not passed"; assert_false mount_log_has "$root" "ignore_case"
}

test_settings_invalid() {
    begin "settings-invalid-entries"
    local root="$HERE/tmp-set-invalid" out
    simple_case "$root" '/dev/sdb1: LABEL="Win" UUID="AB12" TYPE="vfat"' sdb1 sdb sata 0
    part_conf "$root" AB12 "MOUNT=maybe" "NAME=../etc" "AUTOMOUNT=no" "garbage"
    out="$(run_script "$root" 2>&1)"
    ASSERT_MSG="each bad line reported"; assert_true test "$(grep -c "not a valid setting" <<<"$out")" -eq 4
    ASSERT_MSG="bad lines ignored: mounted with the label"; assert_true mounted "$root" "$root/mnt/Win"
    simple_case "$root" '/dev/sdb1: LABEL="Win" UUID="../../x" TYPE="vfat"' sdb1 sdb sata 0
    mkdir -p "$root/x.conf"; part_conf "$root" "../../x" "MOUNT=no" 2>/dev/null
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="a UUID that is not a file name reads no settings"; assert_true mounted "$root" "$root/mnt/Win"
    # Only ASCII blanks are dropped, as Big System Config's reader and writer
    # do: in a UTF-8 locale [[:space:]] would also take U+3000
    simple_case "$root" '/dev/sdb1: LABEL="Win" UUID="AB12" TYPE="vfat"' sdb1 sdb sata 0
    part_conf "$root" AB12 $'\u3000MOUNT=no' $'READONLY=yes\u3000'
    out="$(LANG_UNDER_TEST=C.UTF-8 run_script "$root" 2>&1)"
    ASSERT_MSG="a Unicode blank makes the line invalid"; assert_true test "$(grep -c "not a valid setting" <<<"$out")" -eq 2
    ASSERT_MSG="  ... and it is ignored"; assert_true mount_log_grep "$root" ' -o [^ ]*,rw,'
}

# The folders --plan announces are those the next boot mounts on. "reboot"
# empties the mount table and the status file, as a restart does.
plan_matches_boot() { # ROOT LABEL
    local root="$1" dev decision mp plan ok=0
    plan="$(FAKE_EUID=1000 run_script "$root" --plan 2>/dev/null)"
    : > "$root/proc/mounts"; : > "$root/mount.log"; rm -f "$root/run/big-mount/status"
    run_script "$root" >/dev/null 2>&1
    while IFS=$'\t' read -r _ dev _ decision mp; do
        [ "$decision" = mount ] || continue
        grep -qE -- "^mount .* $dev $mp\$" "$root/mount.log" || { echo "      plan: $dev $mp; boot: $(grep -- " $dev " "$root/mount.log")"; ok=1; }
    done <<< "$plan"
    [ -n "$plan" ] && return "$ok"
}

plan_has_folder() { FAKE_EUID=1000 run_script "$1" --plan 2>/dev/null | grep -q "	$2\$"; }

test_plan_matches_boot() {
    begin "plan-announces-the-folders-of-the-next-boot"
    local root="$HERE/tmp-plan-boot"
    setup_root "$root"
    printf '%s\n' '/dev/sda1: LABEL="Data" UUID="aaa" TYPE="ext4"' '/dev/sdb1: LABEL="Data" UUID="bbb" TYPE="ext4"' \
        '/dev/sdc1: LABEL="Games" UUID="ccc" TYPE="ext4"' '/dev/sdd1: LABEL="a\\b \"q\"" UUID="ddd" TYPE="ext4"' > "$root/fake-blkid"
    lsblk_map "$root" "sda1 sda sata" "sdb1 sdb sata" "sdc1 sdc sata" "sdd1 sdd sata"
    disk "$root" sda; disk "$root" sdb; disk "$root" sdc; disk "$root" sdd
    ASSERT_MSG="same label, nothing mounted"; assert_true plan_matches_boot "$root"
    run_script "$root" >/dev/null 2>&1
    part_conf "$root" aaa "MOUNT=no"
    ASSERT_MSG="the first one turned off while all are mounted"; assert_true plan_matches_boot "$root"
    rm -f "$root/etc/big-mount.d/aaa.conf"; run_script "$root" >/dev/null 2>&1
    part_conf "$root" bbb "NAME=Games"
    ASSERT_MSG="NAME of another partition's label: NAME keeps it"; assert_true plan_matches_boot "$root"
    ASSERT_MSG="  ... and the labeled one moves to Games1"; assert_true mount_log_grep "$root" "/dev/sdc1 $root/mnt/Games1\$"
    echo "/dev/sdx9 $root/mnt/Data ext4 rw 0 0" > "$root/proc/mounts"
    ASSERT_MSG="a folder mounted from elsewhere stays taken in the plan"; assert_false plan_has_folder "$root" "$root/mnt/Data"
}

test_mount_point_names() {
    begin "mount-point-names-never-stack"
    local root="$HERE/tmp-mpnames"
    setup_root "$root"
    printf '%s\n' '/dev/sda1: LABEL="a\\b" UUID="u-1" TYPE="ext4"' '/dev/sda2: LABEL="sdb1" UUID="u-2" TYPE="ext4"' \
        '/dev/sdb1: UUID="u-3" TYPE="ext4"' '/dev/sda3: LABEL="user-mount" UUID="u-4" TYPE="ext4"' > "$root/fake-blkid"
    lsblk_map "$root" "sda1 sda sata" "sda2 sda sata" "sdb1 sdb sata" "sda3 sda sata"
    disk "$root" sda; disk "$root" sdb
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="a \\ in a label becomes _"; assert_true mounted "$root" "$root/mnt/a_b"
    ASSERT_MSG="label sdb1 takes /mnt/sdb1"; assert_true mount_log_grep "$root" "/dev/sda2 $root/mnt/sdb1\$"
    ASSERT_MSG="device sdb1 does not mount over it"; assert_true mount_log_grep "$root" "/dev/sdb1 $root/mnt/sdb11\$"
    ASSERT_MSG="label user-mount: the device name instead"; assert_true mounted "$root" "$root/mnt/sda3"
}

test_plan_output() {
    begin "plan-lists-every-decision"
    local root="$HERE/tmp-plan" out
    setup_root "$root"
    printf '%s\n' '/dev/sda1: LABEL="Data" UUID="u-1" TYPE="ext4"' '/dev/sda2: LABEL="Off" UUID="u-2" TYPE="ext4"' \
        '/dev/sda3: LABEL="Tab" UUID="u-3" TYPE="ext4"' '/dev/sdd1: LABEL="Pen" UUID="u-4" TYPE="vfat"' \
        '/dev/sda4: LABEL="Here" UUID="u-5" TYPE="ext4"' '/dev/sda5: LABEL="NoId" TYPE="ext4"' > "$root/fake-blkid"
    lsblk_map "$root" "sda1 sda sata" "sda2 sda sata" "sda3 sda sata" "sdd1 sdd usb 1" "sda4 sda sata" "sda5 sda sata"
    disk "$root" sda; disk "$root" sdd 1
    echo "/dev/sda3" > "$root/fake-fstab"
    echo "/dev/sda4 $root/mnt/Here ext4 rw 0 0" > "$root/proc/mounts"; mkdir -p "$root/mnt/Here"
    part_conf "$root" u-2 "MOUNT=no"
    out="$(FAKE_EUID=1000 run_script "$root" --plan 2>/dev/null)"
    ASSERT_MSG="only plan lines"; assert_false grep -qv '^plan	' <<<"$out"
    ASSERT_MSG="mount + folder"; assert_true grep -qxF "plan	/dev/sda1	u-1	mount	$root/mnt/Data" <<<"$out"
    ASSERT_MSG="disabled"; assert_true grep -qxF "plan	/dev/sda2	u-2	disabled	" <<<"$out"
    ASSERT_MSG="fstab"; assert_true grep -qxF "plan	/dev/sda3	u-3	fstab	" <<<"$out"
    ASSERT_MSG="external"; assert_true grep -qxF "plan	/dev/sdd1	u-4	external	" <<<"$out"
    ASSERT_MSG="already mounted: its folder"; assert_true grep -qxF "plan	/dev/sda4	u-5	mount	$root/mnt/Here" <<<"$out"
    ASSERT_MSG="no UUID: a dash keeps the columns"; assert_true grep -qxF "plan	/dev/sda5	-	mount	$root/mnt/NoId" <<<"$out"
    ASSERT_MSG="nothing mounted or created"; assert_false test -s "$root/mount.log"
}

test_compat_symlinks() {
    begin "compat-symlinks-independent"
    local root="$HERE/tmp-compat"
    setup_root "$root"
    # /media already exists as real dir — old version would SKIP creating /mnt/user-mount
    mkdir -p "$root/media"
    cat >"$root/fake-blkid" <<'EOF'
EOF
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="/mnt/user-mount symlink created [new-only fix]"; assert_true test -L "$root/mnt/user-mount"
}

test_nvme_removable_parent() {
    begin "nvme-removable-detection"
    local root="$HERE/tmp-nvme"
    setup_root "$root"
    cat >"$root/fake-blkid" <<'EOF'
/dev/nvme0n1p1: LABEL="NVMeDisk" TYPE="ext4"
EOF
    echo "nvme0n1p1 nvme0n1" > "$root/fake-lsblk"
    mkdir -p "$root/sys/block/nvme0n1"; echo 1 > "$root/sys/block/nvme0n1/removable"
    # Old derives parent as "nvme" (broken) → misses removable flag → WRONGLY mounts.
    # New uses lsblk PKNAME → finds "nvme0n1" → removable=1 → skips.
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="NVMe flagged removable is skipped [new-only fix]"; assert_false test -s "$root/mount.log"
}

test_mount_failure_no_symlink() {
    begin "mount-fail-no-symlink"
    local root="$HERE/tmp-mountfail"
    setup_root "$root"
    cat >"$root/fake-blkid" <<'EOF'
/dev/sda1: LABEL="FailMe" TYPE="ext4"
EOF
    echo "sda1 sda" > "$root/fake-lsblk"
    mkdir -p "$root/sys/block/sda"; echo 0 > "$root/sys/block/sda/removable"
    MOUNT_FAIL_DEVS="/dev/sda1" run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="no reverse symlink on mount failure [new-only fix]"; assert_false test -L "$root/mnt/sda1"
}

test_disk_gone_while_mounting() {
    begin "a-disk-gone-while-mounting-is-a-failure"
    local root="$HERE/tmp-mount-gone"
    local a='/dev/sda1: LABEL="Data" UUID="AAAA" TYPE="ext4"'
    setup_root "$root"
    boot_with "$root" "$a"
    part_conf "$root" BBBB "NAME=Data"
    MOUNT_GONE_DEVS=/dev/sdb1 boot_with "$root" '/dev/sdb1: LABEL="Films" UUID="BBBB" TYPE="ext4"'
    ASSERT_MSG="reported as failed"; assert_true status_has "$root" "$root/mnt/Data	failed	mount-exit-32"
    ASSERT_MSG="no link to its empty folder"; assert_false test -L "$root/mnt/sdb1"
    ASSERT_MSG="the folder stays with the disk that had it"
    assert_true test "$(<"$root/var/lib/big-mount/folders")" = $'AAAA\tData\tData'
}

test_link_leaves_recorded_folder() {
    begin "no-link-in-the-folder-of-a-disk-away"
    local root="$HERE/tmp-link-recorded"
    setup_root "$root"
    boot_with "$root" '/dev/sda1: LABEL="sdb1" UUID="AAAA" TYPE="ext4"'
    rmdir "$root/mnt/sdb1"
    boot_with "$root" '/dev/sdb1: LABEL="Data" UUID="BBBB" TYPE="ext4"'
    ASSERT_MSG="the other disk is mounted"; assert_true mounted "$root" "$root/mnt/Data"
    ASSERT_MSG="and not reachable at the recorded path"; assert_false test -e "$root/mnt/sdb1"
}

test_proc_mounts_prefix_match() {
    begin "proc-mounts-prefix-match"
    local root="$HERE/tmp-prefix"
    setup_root "$root"
    cat >"$root/fake-blkid" <<'EOF'
/dev/sda1: LABEL="One" TYPE="ext4"
EOF
    echo "sda1 sda" > "$root/fake-lsblk"
    mkdir -p "$root/sys/block/sda"; echo 0 > "$root/sys/block/sda/removable"
    # Unrelated device with prefix-matching name already mounted somewhere.
    # Old's `grep "^/dev/$PARTITION"` matches sda10 when looking for sda1 → skips erroneously.
    echo "/dev/sda10 /somewhere ext4 rw 0 0" > "$root/proc/mounts"
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="sda1 mounted despite sda10 in mounts [new-only fix]"; assert_true mount_log_has "$root" "/dev/sda1"
}

test_slash_in_label() {
    begin "slash-in-label-sanitized"
    local root="$HERE/tmp-slash"
    setup_root "$root"
    cat >"$root/fake-blkid" <<'EOF'
/dev/sda1: LABEL="Foo/Bar" TYPE="ext4"
EOF
    echo "sda1 sda" > "$root/fake-lsblk"
    mkdir -p "$root/sys/block/sda"; echo 0 > "$root/sys/block/sda/removable"
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="slash in label replaced with underscore [new-only fix]"
    assert_true mount_log_has "$root" "$root/mnt/Foo_Bar"
}

# ----- helpers for the scenarios below -----
# disk ROOT DISK [REMOVABLE]: fake sysfs entry for a whole disk
disk() { mkdir -p "$1/sys/block/$2"; echo "${3:-0}" > "$1/sys/block/$2/removable"; }
# lsblk_map ROOT "part parent [TRAN] [HOTPLUG]"...
lsblk_map() { local r="$1"; shift; printf '%s\n' "$@" > "$r/fake-lsblk"; }
udev_props() { local r="$1" n="$2"; shift 2; printf '%s\n' "$@" > "$r/fake-udev/$n"; }
mounted() { awk -v t="$2" '$NF == t { f = 1 } END { exit !f }' "$1/mount.log"; }
status_has() { grep -qF -- "$2" "$1/run/big-mount/status" 2>/dev/null; }

simple_case() { # ROOT BLKID_LINE PART DISK [TRAN] [HOTPLUG]
    setup_root "$1"
    echo "$2" > "$1/fake-blkid"
    lsblk_map "$1" "$3 $4 ${5:-} ${6:-}"
    disk "$1" "$4"
}

# Device identification

test_usb_rm0_transport() {
    begin "usb-hdd-rm0-transport-usb"
    local root="$HERE/tmp-usb-rm0"
    simple_case "$root" '/dev/sdd1: LABEL="Externo" TYPE="ntfs"' sdd1 sdd usb 1
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="USB HDD with RM=0 is left to UDisks"; assert_false test -s "$root/mount.log"
    ASSERT_MSG="no ntfsfix on external NTFS"; assert_false test -s "$root/ntfsfix.log"
}

test_usb_rm0_tran_only() {
    begin "usb-rm0-tran-only"
    local root="$HERE/tmp-usb-tran"
    simple_case "$root" '/dev/sdd1: LABEL="SSD" TYPE="exfat"' sdd1 sdd usb 0
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="TRAN=usb alone is enough"; assert_false test -s "$root/mount.log"
}

test_usb_rm0_udev_only() {
    begin "usb-rm0-udev-bus-only"
    local root="$HERE/tmp-usb-udev"
    simple_case "$root" '/dev/sdd1: LABEL="SSD" TYPE="ext4"' sdd1 sdd "" 0
    udev_props "$root" sdd1 "ID_BUS=usb"
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="ID_BUS=usb alone is enough"; assert_false test -s "$root/mount.log"
}

test_usb_rm0_idpath_only() {
    begin "usb-rm0-id-path-only"
    local root="$HERE/tmp-usb-path"
    simple_case "$root" '/dev/sdd1: LABEL="Dock" TYPE="ext4"' sdd1 sdd "" 0
    udev_props "$root" sdd1 "ID_PATH=pci-0000:00:14.0-usb-0:2:1.0-scsi-0:0:0:0"
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="ID_PATH through USB (dock) is enough"; assert_false test -s "$root/mount.log"
}

test_usb_multi_partition() {
    begin "usb-multi-partition"
    local root="$HERE/tmp-usb-multi"
    setup_root "$root"
    printf '%s\n' '/dev/sde1: LABEL="Win" TYPE="ntfs"' '/dev/sde2: LABEL="Linux" TYPE="ext4"' \
        '/dev/sde3: LABEL="Pen" TYPE="vfat"' > "$root/fake-blkid"
    lsblk_map "$root" "sde1 sde usb 1" "sde2 sde usb 1" "sde3 sde usb 1"
    disk "$root" sde
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="no partition of the USB disk is mounted"; assert_false test -s "$root/mount.log"
}

test_hotplug_nvme_thunderbolt() {
    begin "nvme-thunderbolt-hotplug"
    local root="$HERE/tmp-tbt"
    simple_case "$root" '/dev/nvme1n1p1: LABEL="TBT" TYPE="ext4"' nvme1n1p1 nvme1n1 nvme 1
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="hot-pluggable NVMe enclosure is left to UDisks"; assert_false test -s "$root/mount.log"
}

test_internal_nvme() {
    begin "internal-nvme"
    local root="$HERE/tmp-nvme-int"
    simple_case "$root" '/dev/nvme0n1p3: LABEL="Arquivos" TYPE="btrfs"' nvme0n1p3 nvme0n1 nvme 0
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="internal NVMe mounted at /mnt/Arquivos"; assert_true mounted "$root" "$root/mnt/Arquivos"
    ASSERT_MSG="btrfs gets generic options (no uid=)"; assert_false mount_log_grep "$root" "uid="
}

test_sd_card() {
    begin "sd-card"
    local root="$HERE/tmp-sd"
    simple_case "$root" '/dev/mmcblk0p1: LABEL="CAMERA" TYPE="exfat"' mmcblk0p1 mmcblk0 "" 0
    mkdir -p "$root/sys/block/mmcblk0/device"; echo SD > "$root/sys/block/mmcblk0/device/type"
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="SD card in internal reader is left to UDisks"; assert_false test -s "$root/mount.log"
}

test_sd_card_udev_flag() {
    begin "sd-card-udev-flag"
    local root="$HERE/tmp-sd-udev"
    simple_case "$root" '/dev/sdf1: LABEL="CARD" TYPE="vfat"' sdf1 sdf "" 0
    udev_props "$root" sdf1 "ID_DRIVE_FLASH_SD=1"
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="ID_DRIVE_FLASH_SD is enough"; assert_false test -s "$root/mount.log"
}

test_emmc_internal() {
    begin "emmc-internal"
    local root="$HERE/tmp-emmc"
    simple_case "$root" '/dev/mmcblk1p3: LABEL="Dados" TYPE="ext4"' mmcblk1p3 mmcblk1 "" 0
    mkdir -p "$root/sys/block/mmcblk1/device"; echo MMC > "$root/sys/block/mmcblk1/device/type"
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="soldered eMMC is internal"; assert_true mounted "$root" "$root/mnt/Dados"
}

test_esata_udisks_system() {
    begin "esata-udisks-system-0"
    local root="$HERE/tmp-esata"
    simple_case "$root" '/dev/sdg1: LABEL="Bay" TYPE="ext4"' sdg1 sdg sata 0
    udev_props "$root" sdg1 "UDISKS_SYSTEM=0"
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="UDISKS_SYSTEM=0 (eSATA rule) is left to UDisks"; assert_false test -s "$root/mount.log"
}

test_udev_settle_then_mount() {
    begin "udev-late-then-settled"
    local root="$HERE/tmp-udev-late"
    simple_case "$root" '/dev/sda1: LABEL="Data" TYPE="ext4"' sda1 sda sata 0
    : > "$root/fake-udev/sda1.uninit"
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="udevadm settle requested once"; assert_true grep -q "udevadm settle" "$root/udevadm.log"
    ASSERT_MSG="mounted after udev finished"; assert_true mounted "$root" "$root/mnt/Data"
}

test_udev_never_ready() {
    begin "udev-never-ready"
    local root="$HERE/tmp-udev-never"
    simple_case "$root" '/dev/sda1: LABEL="Data" TYPE="ext4"' sda1 sda sata 0
    : > "$root/fake-udev/sda1.uninit-forever"
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="unknown device is not mounted"; assert_false test -s "$root/mount.log"
}

test_virtual_devices() {
    begin "virtual-devices-skipped"
    local root="$HERE/tmp-virtual"
    setup_root "$root"
    printf '%s\n' '/dev/mapper/luks-1234: LABEL="Crypt" TYPE="ext4"' '/dev/dm-3: TYPE="xfs"' \
        '/dev/loop3: LABEL="Img" TYPE="ext4"' '/dev/zram0: TYPE="ext4"' > "$root/fake-blkid"
    lsblk_map "$root" "loop3" "zram0"
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="mapper/dm/loop/zram never mounted"; assert_false test -s "$root/mount.log"
}

test_non_filesystems() {
    begin "containers-and-members-skipped"
    local root="$HERE/tmp-nonfs"
    setup_root "$root"
    printf '%s\n' '/dev/sda1: UUID="a" TYPE="crypto_LUKS" PARTLABEL="cofre"' \
        '/dev/sda2: UUID="b" TYPE="LVM2_member"' '/dev/sda3: UUID="c" TYPE="linux_raid_member"' \
        '/dev/sda4: TYPE="isw_raid_member"' '/dev/sda5: TYPE="BitLocker"' \
        '/dev/sda6: PARTLABEL="Microsoft reserved partition" PARTUUID="x"' > "$root/fake-blkid"
    lsblk_map "$root" "sda1 sda" "sda2 sda" "sda3 sda" "sda4 sda" "sda5 sda" "sda6 sda"
    disk "$root" sda
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="no mount attempted"; assert_false test -s "$root/mount.log"
    ASSERT_MSG="no directory left in /mnt"; assert_false test -e "$root/mnt/cofre"
    ASSERT_MSG="no directory for the MSR"; assert_false test -e "$root/mnt/Microsoft_reserved_partition"
}

test_fstab_managed() {
    begin "fstab-managed-skipped"
    local root="$HERE/tmp-fstab"
    simple_case "$root" '/dev/sda1: LABEL="Data" TYPE="ext4"' sda1 sda sata 0
    echo /dev/sda1 > "$root/fake-fstab"
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="partition in /etc/fstab is never touched"; assert_false test -s "$root/mount.log"
}

test_device_swapped_during_scan() {
    begin "device-swapped-during-scan"
    local root="$HERE/tmp-swapped"
    simple_case "$root" '/dev/sda1: LABEL="Data" TYPE="ext4"' sda1 sda sata 0
    echo 7 > "$root/sys/block/sda/diskseq"
    : > "$root/fake-udev/sda.swap-diskseq"
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="not mounted when diskseq changed"; assert_false test -s "$root/mount.log"
}

# Filesystems and options

test_fat_regex_bug() {
    begin "ext4-partlabel-containing-fat"
    local root="$HERE/tmp-fatregex"
    simple_case "$root" '/dev/sda1: LABEL="Dados" UUID="x" TYPE="ext4" PARTLABEL="backup-fat32-old"' sda1 sda sata 0
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="ext4 mounted"; assert_true mounted "$root" "$root/mnt/Dados"
    ASSERT_MSG="ext4 does not get FAT options [new-only fix]"; assert_false mount_log_grep "$root" "uid=|umask="
}

test_exfat_options() {
    begin "exfat-options"
    local root="$HERE/tmp-exfat"
    simple_case "$root" '/dev/sda2: LABEL="Shared" TYPE="exfat"' sda2 sda sata 0
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="exFAT gets uid/gid/umask"; assert_true mount_log_grep "$root" "uid=[0-9]+,gid=[0-9]+,.*umask=000"
}

test_generic_filesystems() {
    begin "xfs-f2fs-generic-options"
    local root="$HERE/tmp-generic"
    setup_root "$root"
    printf '%s\n' '/dev/sda1: LABEL="X" TYPE="xfs"' '/dev/sda2: LABEL="F" TYPE="f2fs"' > "$root/fake-blkid"
    lsblk_map "$root" "sda1 sda sata" "sda2 sda sata"
    disk "$root" sda
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="XFS mounted"; assert_true mounted "$root" "$root/mnt/X"
    ASSERT_MSG="F2FS mounted"; assert_true mounted "$root" "$root/mnt/F"
    ASSERT_MSG="no FAT/NTFS-only options"; assert_false mount_log_grep "$root" "uid=|umask="
}

test_ntfs_hibernated() {
    begin "ntfs-hibernated-read-only"
    local root="$HERE/tmp-ntfs-hiber"
    simple_case "$root" '/dev/sdb3: LABEL="Windows" UUID="BE02" TYPE="ntfs"' sdb3 sdb sata 0
    MOUNT_RC_RW="/dev/sdb3=14" run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="read-only retry"; assert_true mount_log_grep "$root" "lowntfs-3g -o uid=[0-9]+,gid=[0-9]+,ro,"
    ASSERT_MSG="never remove_hiberfile"; assert_false mount_log_grep "$root" "remove_hiberfile"
    ASSERT_MSG="status says ro + hibernated"; assert_true status_has "$root" "ro	ntfs-hibernated"
    ASSERT_MSG="no ntfsfix"; assert_false test -s "$root/ntfsfix.log"
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="a restart keeps the reason"; assert_true status_has "$root" "ro	ntfs-hibernated"
}

test_linux_hibernated() {
    begin "hibernated-linux-everything-read-only"
    local root="$HERE/tmp-linux-hibernated" type
    local volumes=('/dev/sda1: UUID="u-1" TYPE="swsuspend"' '/dev/sda2: LABEL="ext4" UUID="u-2" TYPE="ext4"'
        '/dev/sda3: LABEL="btrfs" UUID="u-3" TYPE="btrfs"' '/dev/sda4: LABEL="xfs" UUID="u-4" TYPE="xfs"'
        '/dev/sda5: LABEL="f2fs" UUID="u-5" TYPE="f2fs"' '/dev/sda6: LABEL="ntfs" UUID="u-6" TYPE="ntfs"'
        '/dev/sda7: LABEL="vfat" UUID="u-7" TYPE="vfat"' '/dev/sda8: LABEL="Mine" UUID="u-8" TYPE="ext4"')
    setup_root "$root"
    part_conf "$root" u-8 "READONLY=yes"
    boot_with "$root" "${volumes[@]}"
    ASSERT_MSG="its memory is not mounted"; assert_false mount_log_has "$root" "/dev/sda1"
    ASSERT_MSG="  ... nor in the plan"; assert_false grep -q /dev/sda1 <<<"$(run_script "$root" --plan 2>/dev/null)"
    ASSERT_MSG="nothing is mounted for writing"; assert_false mount_log_grep "$root" '[ ,]rw,'
    for type in ext4 btrfs xfs f2fs ntfs vfat; do
        ASSERT_MSG="$type: the reason"; assert_true status_has "$root" "$root/mnt/$type	ro	linux-hibernated"
    done
    for type in xfs f2fs; do
        ASSERT_MSG="$type: no log replay"; assert_true mount_log_grep "$root" "[ ,]ro,.*,norecovery .* $root/mnt/$type\$"
    done
    ASSERT_MSG="btrfs: no log replay"; assert_true mount_log_grep "$root" "[ ,]ro,.*,rescue=nologreplay .* $root/mnt/btrfs\$"
    for type in 2 5 8; do
        ASSERT_MSG="ext4 and f2fs: sda$type refuses writes before it is mounted"
        assert_true grep -Pzq "blockdev --setro /dev/sda$type\nmount [^\n]*(noload|norecovery) /dev/sda$type " "$root/mount.log"
    done
    ASSERT_MSG="read-only by choice keeps its reason"; assert_true status_has "$root" "$root/mnt/Mine	ro	readonly-setting"
    touch "$root/blockdev-fails"
    boot_with "$root" "${volumes[0]}" "${volumes[1]}" "${volumes[2]}"
    ASSERT_MSG="not mounted when the device still accepts writes"; assert_false mounted "$root" "$root/mnt/ext4"
    ASSERT_MSG="  ... and the status says so"; assert_true status_has "$root" "$root/mnt/ext4	failed"
    ASSERT_MSG="  ... while the others are"; assert_true mounted "$root" "$root/mnt/btrfs"
    boot_with "$root" '/dev/sda1: UUID="u-1" TYPE="swap"' "${volumes[1]}"
    ASSERT_MSG="resumed and shut down: writable again"; assert_true status_has "$root" "$root/mnt/ext4	rw	-"
    ASSERT_MSG="  ... and no device refuses writes"; assert_false mount_log_has "$root" blockdev
}

test_ntfs_silent_readonly_fallback() {
    begin "ntfs-driver-falls-back-to-read-only"
    local root="$HERE/tmp-ntfs-fallback"
    simple_case "$root" '/dev/sdb3: LABEL="Windows" UUID="BE02" TYPE="ntfs"' sdb3 sdb sata 0
    MOUNT_FALLBACK_RO="/dev/sdb3" run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="single mount call (driver handled it)"; assert_true test "$(grep -c '^mount' "$root/mount.log")" -eq 1
    ASSERT_MSG="real state recorded: ro ntfs-readonly"; assert_true status_has "$root" "ro	ntfs-readonly"
}

test_ntfs_hibernated_readonly_fallback() {
    begin "hibernated-ntfs-read-only-fallback"
    local root="$HERE/tmp-ntfs-hibr"
    simple_case "$root" '/dev/sdb3: LABEL="Windows" UUID="BE02" TYPE="ntfs"' sdb3 sdb sata 0
    # The folder is reused while nothing is mounted on it; the stub mount
    # leaves its content in place, standing in for the volume's files
    mkdir -p "$root/mnt/Windows"
    printf 'HIBR\0\0\0\0' > "$root/mnt/Windows/hiberfil.sys"
    MOUNT_FALLBACK_RO="/dev/sdb3" run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="hiberfil.sys signature recorded as ntfs-hibernated"; assert_true status_has "$root" "ro	ntfs-hibernated"
    # A FIFO in its place (a crafted volume) would hold a read until a writer
    # comes: never opened
    simple_case "$root" '/dev/sdb3: LABEL="Windows" UUID="BE02" TYPE="ntfs"' sdb3 sdb sata 0
    mkdir -p "$root/mnt/Windows"
    mkfifo "$root/mnt/Windows/hiberfil.sys"
    MOUNT_FALLBACK_RO="/dev/sdb3" run_script "$root" >/dev/null 2>&1 &
    local pid=$! n=0
    while kill -0 "$pid" 2>/dev/null && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
    local held=""
    # A reader still waiting gets a writer, so the run ends either way
    kill -0 "$pid" 2>/dev/null && { held=1; : > "$root/mnt/Windows/hiberfil.sys"; }
    wait "$pid"
    ASSERT_MSG="  ... a FIFO in its place is never opened"; assert_true test -z "$held"
    ASSERT_MSG="  ... and the volume is ntfs-readonly"; assert_true status_has "$root" "ro	ntfs-readonly"
}

test_write_protected_fallback() {
    begin "write-protected-device-read-only-fallback"
    local root="$HERE/tmp-wp-fallback"
    simple_case "$root" '/dev/sda1: LABEL="Old" UUID="w" TYPE="ext4"' sda1 sda sata 0
    MOUNT_FALLBACK_RO="/dev/sda1" run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="real state recorded: ro readonly-fallback"; assert_true status_has "$root" "ro	readonly-fallback"
}

test_ntfs_inconsistent_unmountable() {
    begin "ntfs-inconsistent-fails-cleanly"
    local root="$HERE/tmp-ntfs-bad"
    simple_case "$root" '/dev/sdb3: LABEL="Quebrado" UUID="BE02" TYPE="ntfs"' sdb3 sdb sata 0
    MOUNT_RC_RW="/dev/sdb3=13" MOUNT_RC_RO="/dev/sdb3=13" run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="status records the failure"; assert_true status_has "$root" "failed	ntfs-inconsistent"
    ASSERT_MSG="created directory removed"; assert_false test -e "$root/mnt/Quebrado"
    ASSERT_MSG="no reverse symlink"; assert_false test -L "$root/mnt/sdb3"
}

test_failed_mount_keeps_existing_dir() {
    begin "failed-mount-keeps-preexisting-dir"
    local root="$HERE/tmp-keepdir"
    simple_case "$root" '/dev/sda1: LABEL="Old" TYPE="ext4"' sda1 sda sata 0
    mkdir -p "$root/mnt/Old"; : > "$root/mnt/Old/.keep"
    MOUNT_FAIL_DEVS="/dev/sda1" run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="pre-existing directory untouched"; assert_true test -e "$root/mnt/Old/.keep"
}

# Permission policy (/etc/big-mount.conf)

test_permissions_default_shared() {
    begin "permissions-default-is-shared"
    local root="$HERE/tmp-perm-default"
    simple_case "$root" '/dev/sdb1: LABEL="Win" TYPE="ntfs"' sdb1 sdb sata 0
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="no config file: umask=000 as before"; assert_true mount_log_grep "$root" ",umask=000,"
}

test_permissions_owner() {
    begin "permissions-owner"
    local root="$HERE/tmp-perm-owner"
    setup_root "$root"
    printf '%s\n' '/dev/sdb1: LABEL="Win" TYPE="ntfs"' '/dev/sdb2: LABEL="Pen" TYPE="exfat"' \
        '/dev/sdb3: LABEL="Lin" TYPE="ext4"' > "$root/fake-blkid"
    lsblk_map "$root" "sdb1 sdb sata" "sdb2 sdb sata" "sdb3 sdb sata"
    disk "$root" sdb
    printf '# comment\n  PERMISSIONS = owner   # trailing comment\n' > "$root/etc/big-mount.conf"
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="NTFS: owner writes, others read"; assert_true mount_log_grep "$root" "lowntfs-3g .*,dmask=022,fmask=022,"
    ASSERT_MSG="exFAT: owner writes, others read"; assert_true mount_log_grep "$root" "noatime,rw,dmask=022,fmask=022,.*/dev/sdb2"
    ASSERT_MSG="no umask=000 left"; assert_false mount_log_grep "$root" "umask=000"
    ASSERT_MSG="ext4 unaffected"; assert_true mount_log_grep "$root" "-o noatime,rw,nodev,nosuid,nofail,x-gvfs-show /dev/sdb3"
}

test_permissions_private_and_bad_value() {
    begin "permissions-private-and-invalid"
    local root="$HERE/tmp-perm-private"
    simple_case "$root" '/dev/sdb1: LABEL="Win" TYPE="vfat"' sdb1 sdb sata 0
    echo "PERMISSIONS=private" > "$root/etc/big-mount.conf"
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="private: umask=077"; assert_true mount_log_grep "$root" ",umask=077,"
    simple_case "$root" '/dev/sdb1: LABEL="Win" TYPE="vfat"' sdb1 sdb sata 0
    printf 'PERMISSIONS=%%s%%n$(touch %s/PWNED)\n' "$root" > "$root/etc/big-mount.conf"
    local out; out="$(run_script "$root" 2>&1)"
    ASSERT_MSG="value with printf directives is printed, not interpreted"; assert_true grep -qF "ignoring 'PERMISSIONS=%s%n" <<<"$out"
    ASSERT_MSG="invalid value falls back to shared"; assert_true mount_log_grep "$root" ",umask=000,"
    ASSERT_MSG="config is data, never executed"; assert_false test -e "$root/PWNED"
}

# Labels and paths

test_dot_labels() {
    begin "dot-and-dotdot-labels"
    local root="$HERE/tmp-dots"
    setup_root "$root"
    printf '%s\n' '/dev/sda1: LABEL=".." TYPE="ext4"' '/dev/sda2: LABEL="." TYPE="ext4"' > "$root/fake-blkid"
    lsblk_map "$root" "sda1 sda sata" "sda2 sda sata"
    disk "$root" sda
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="never mounts on /mnt/.. [new-only fix]"; assert_false mount_log_has "$root" "$root/mnt/.."
    ASSERT_MSG="never mounts on /mnt/. [new-only fix]"; assert_false mount_log_grep "$root" "$root/mnt/\.( |$)"
    ASSERT_MSG="falls back to /mnt/sda1"; assert_true mounted "$root" "$root/mnt/sda1"
    ASSERT_MSG="falls back to /mnt/sda2"; assert_true mounted "$root" "$root/mnt/sda2"
}

test_unicode_label() {
    begin "unicode-label-preserved"
    local root="$HERE/tmp-unicode"
    simple_case "$root" '/dev/sda1: LABEL="Fotos Família ✓" TYPE="ext4"' sda1 sda sata 0
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="UTF-8 kept, spaces replaced"; assert_true mounted "$root" "$root/mnt/Fotos_Família_✓"
}

test_quoted_label() {
    begin "escaped-quote-in-label"
    local root="$HERE/tmp-quote"
    simple_case "$root" '/dev/sda1: LABEL="My \"Disk\"" UUID="q" TYPE="ext4"' sda1 sda sata 0
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="label unescaped as one path component"; assert_true mounted "$root" "$root/mnt/My_\"Disk\""
}

test_label_command_substitution() {
    begin "label-is-never-executed"
    local root="$HERE/tmp-inject"
    simple_case "$root" '/dev/sda1: LABEL="$(touch PWNED)`touch PWNED2`" TYPE="ext4"' sda1 sda sata 0
    (cd "$root" && run_script "$root" >/dev/null 2>&1)
    ASSERT_MSG="no command executed from label"; assert_false test -e "$root/PWNED"
    ASSERT_MSG="no backtick executed from label"; assert_false test -e "$root/PWNED2"
}

test_stale_reverse_symlink() {
    begin "stale-reverse-symlink-refreshed"
    local root="$HERE/tmp-stale-link"
    setup_root "$root"
    mkdir -p "$root/mnt/Data" "$root/mnt/Other"
    ln -s "$root/mnt/Data" "$root/mnt/sdb1"
    printf '%s\n' '/dev/sda1: LABEL="Data" TYPE="ext4"' '/dev/sdb1: LABEL="Other" TYPE="ext4"' > "$root/fake-blkid"
    lsblk_map "$root" "sda1 sda sata" "sdb1 sdb sata"
    disk "$root" sda; disk "$root" sdb
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="/mnt/sdb1 points to sdb1's mount [new-only fix]"
    assert_true test "$(readlink "$root/mnt/sdb1")" = "$root/mnt/Other"
    ASSERT_MSG="/mnt/sda1 points to sda1's mount"
    assert_true test "$(readlink "$root/mnt/sda1")" = "$root/mnt/Data"
}

# Operation

test_dry_run() {
    begin "dry-run"
    local root="$HERE/tmp-dry"
    simple_case "$root" '/dev/sda1: LABEL="Data" TYPE="ext4"' sda1 sda sata 0
    local out
    out="$(run_script "$root" --dry-run 2>&1)"
    ASSERT_MSG="no mount executed"; assert_false test -s "$root/mount.log"
    ASSERT_MSG="no directory created"; assert_false test -e "$root/mnt/Data"
    ASSERT_MSG="plan printed"; assert_true grep -q "dry-run: mount -o noatime,rw" <<<"$out"
    ASSERT_MSG="no status file written"; assert_false test -e "$root/run/big-mount/status"
}

test_status_and_lock() {
    begin "status-file-and-lock"
    local root="$HERE/tmp-status"
    simple_case "$root" '/dev/sda1: LABEL="Data" UUID="u-1" TYPE="ext4"' sda1 sda sata 0
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="status entry"; assert_true status_has "$root" "/dev/sda1	u-1	$root/mnt/Data	rw	-"
    ASSERT_MSG="status header"; assert_true status_has "$root" "# big-mount status v1"
    ASSERT_MSG="lock file used"; assert_true test -e "$root/run/lock/big-mount.lock"
    ASSERT_MSG="mount helpers do not inherit the lock (FUSE daemons outlive bigmount)"; assert_false test -s "$root/fd.log"
}

# The unit's timeout kills a run held by a hanging mount: the partitions
# mounted before it keep their line, which the NTFS repair needs.
test_status_survives_timeout() {
    begin "status-kept-when-the-run-is-killed"
    local root="$HERE/tmp-status-kill"
    setup_root "$root"
    printf '%s\n' '/dev/sda1: LABEL="Data" UUID="u-1" TYPE="ext4"' '/dev/sda2: LABEL="Hang" UUID="u-2" TYPE="ext4"' > "$root/fake-blkid"
    lsblk_map "$root" "sda1 sda sata" "sda2 sda sata"
    disk "$root" sda
    MOUNT_KILL_DEV=/dev/sda2 run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="the run was stopped at the hanging mount"; assert_false status_has "$root" "/dev/sda2"
    ASSERT_MSG="the mount made before it is described"; assert_true status_has "$root" "/dev/sda1	u-1	$root/mnt/Data	rw	-"
    ASSERT_MSG="no half-written file left"; assert_false test -e "$root/run/big-mount/status.new"
    # A later run that mounts nothing still drops the line of what is gone
    : > "$root/proc/mounts"; echo "/dev/sda1" > "$root/fake-fstab"; echo "/dev/sda2" >> "$root/fake-fstab"
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="a run that adds no line replaces the status"; assert_false status_has "$root" "/dev/sda1"
    ASSERT_MSG="  ... and leaves no half-written file"; assert_false test -e "$root/run/big-mount/status.new"
}

test_lock_released_with_fuse_daemon() {
    begin "lock-free-while-ntfs-daemon-lives"
    local root="$HERE/tmp-lock-fuse"
    simple_case "$root" '/dev/sdb3: LABEL="Win" UUID="w" TYPE="ntfs"' sdb3 sdb sata 0
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="second run is not blocked by the first one's lock"
    assert_true bash -c 'exec 9>"$1"; flock -n 9' _ "$root/run/lock/big-mount.lock"
}

# Field report
# A user ran bigmount on a computer with an NVMe disk and got, for every
# command: "grep: /var/lib/sddm/state.conf: Permission denied",
# "cat: /sys/block/nvme/removable: No such file or directory" and
# "Error looking up object for device /dev/nvme". These fail on the
# script of the biglinux-stable package (tests/bigmount.old.sh).

test_field_report_messages() {
    begin "field-report-sddm-and-nvme"
    local root="$HERE/tmp-field"
    setup_root "$root"
    printf '%s\n' '/dev/nvme0n1p1: UUID="AB12-CD34" TYPE="vfat" PARTLABEL="EFI system partition"' \
        '/dev/nvme0n1p2: LABEL="Arquivos" UUID="u-2" TYPE="ext4"' > "$root/fake-blkid"
    lsblk_map "$root" "nvme0n1p1 nvme0n1 nvme 0" "nvme0n1p2 nvme0n1 nvme 0"
    disk "$root" nvme0n1
    echo "User=$(id -un)" > "$root/var/lib/sddm/state.conf"
    chmod 000 "$root/var/lib/sddm/state.conf"
    run_script "$root" >/dev/null 2>"$root/stderr"
    chmod 644 "$root/var/lib/sddm/state.conf"
    if [ "$EUID" -ne 0 ]; then
        ASSERT_MSG="an unreadable SDDM state file gives no 'Permission denied'"
        assert_false grep -q 'state.conf' "$root/stderr"
    fi
    ASSERT_MSG="never reads /sys/block/nvme/ (a device name cut at the first digit)"
    assert_false grep -q '/sys/block/nvme/' "$root/stderr"
    ASSERT_MSG="UDisks2 is never asked about /dev/nvme"
    assert_false grep -qE '/dev/nvme( |$)' "$root/udisksctl.log"
    ASSERT_MSG="no error output at all"
    assert_false test -s "$root/stderr"
    ASSERT_MSG="the internal NVMe partition is still mounted"
    assert_true mounted "$root" "$root/mnt/Arquivos"
}

test_mmc_name_not_cut() {
    begin "field-report-mmc-name"
    local root="$HERE/tmp-field-mmc"
    simple_case "$root" '/dev/mmcblk0p1: LABEL="CAMERA" TYPE="exfat"' mmcblk0p1 mmcblk0 "" 0
    echo 1 > "$root/sys/block/mmcblk0/removable"
    run_script "$root" >/dev/null 2>"$root/stderr"
    ASSERT_MSG="never reads /sys/block/mmcblk/ (cut name)"; assert_false grep -q '/sys/block/mmcblk/' "$root/stderr"
    ASSERT_MSG="removable card read through its real name is left to UDisks"; assert_false test -s "$root/mount.log"
}

test_user_runs_boot_mode() {
    begin "user-runs-bigmount-without-options"
    local root="$HERE/tmp-user-run" rc
    simple_case "$root" '/dev/sda1: LABEL="Data" TYPE="ext4"' sda1 sda sata 0
    : > "$root/run/lock/big-mount.lock"; chmod 444 "$root/run/lock/big-mount.lock"
    FAKE_EUID=1000 run_script "$root" >"$root/stdout" 2>"$root/stderr"; rc=$?
    ASSERT_MSG="exit 5 (not authorized)"; assert_true test "$rc" -eq 5
    ASSERT_MSG="explains that big-mount.service does it at boot"; assert_true grep -q 'big-mount.service' "$root/stderr"
    ASSERT_MSG="no raw permission error"; assert_false grep -qi 'permission denied\|negada' "$root/stderr"
    ASSERT_MSG="not the misleading 'another bigmount is still running'"; assert_false grep -q 'still running' "$root/stderr" "$root/stdout"
    ASSERT_MSG="nothing mounted"; assert_false test -s "$root/mount.log"
}

test_root_terminal_run_uses_service() {
    begin "root-terminal-run-restarts-the-service"
    local root="$HERE/tmp-root-terminal" rc
    simple_case "$root" '/dev/sdb1: LABEL="Win" TYPE="ntfs"' sdb1 sdb sata 0
    echo "0::/user.slice/user-1000.slice/session-3.scope" > "$root/proc/self-cgroup"
    run_script "$root" >"$root/stdout" 2>&1; rc=$?
    ASSERT_MSG="systemctl restart big-mount.service"; assert_true grep -qx "restart big-mount.service" "$root/systemctl.log"
    ASSERT_MSG="exit status of systemctl"; assert_true test "$rc" -eq 0
    ASSERT_MSG="names the journal"; assert_true grep -q "journalctl -b -u big-mount" "$root/stdout"
    ASSERT_MSG="nothing mounted from the terminal"; assert_false test -s "$root/mount.log"
    rm -r "$root/run/systemd/system"
    run_script "$root" >/dev/null 2>&1
    ASSERT_MSG="without systemd it mounts itself"; assert_true mount_log_has "$root" "/dev/sdb1"
}

test_unknown_last_user() {
    begin "sddm-names-unknown-account"
    local root="$HERE/tmp-ghost" first
    simple_case "$root" '/dev/sda1: LABEL="Win" TYPE="ntfs"' sda1 sda sata 0
    echo "User=no-such-account-$$" > "$root/var/lib/sddm/state.conf"
    first="$(getent passwd | awk -F: '$3 >= 1000 && $3 <= 60000 { print $3; exit }')"
    run_script "$root" >"$root/stdout" 2>&1
    ASSERT_MSG="an unknown account is reported"; assert_true grep -q 'no-such-account' "$root/stdout"
    if [ -n "$first" ]; then
        ASSERT_MSG="files belong to the first person account (uid=$first)"; assert_true mount_log_has "$root" "uid=$first,"
    else
        ASSERT_MSG="no person account: files belong to root, never a made-up uid"; assert_true mount_log_has "$root" "uid=0,"
    fi
}

test_lock_file_unwritable() {
    begin "lock-file-cannot-be-opened"
    local root="$HERE/tmp-lock-ro"
    [ "$EUID" -eq 0 ] && { echo "  (skipped as root: permissions are not enforced)"; return; }
    simple_case "$root" '/dev/sda1: LABEL="Data" TYPE="ext4"' sda1 sda sata 0
    : > "$root/run/lock/big-mount.lock"; chmod 444 "$root/run/lock/big-mount.lock"
    run_script "$root" >"$root/stdout" 2>"$root/stderr"
    ASSERT_MSG="says the lock file cannot be opened"; assert_true grep -q 'cannot open the lock file' "$root/stdout"
    ASSERT_MSG="not the misleading 'another bigmount is still running'"; assert_false grep -q 'still running' "$root/stdout"
    ASSERT_MSG="no raw shell error"; assert_false test -s "$root/stderr"
}

# Safety policy: forbidden operations in shipped code

test_no_destructive_commands() {
    begin "no-destructive-commands-shipped"
    local hits
    # Executable lines only: comments excluded
    hits="$(grep -rnE '(^|[;&|[:space:]])(ntfsfix|mkfs(\.[a-z0-9]+)?|wipefs|fsck(\.[a-z0-9]+)?|e2fsck|xfs_repair|sgdisk|parted|fdisk)[[:space:]]|btrfs[[:space:]]+check|umount[[:space:]]+-[a-zA-Z]*[fl]|kill[[:space:]]+-(9|KILL|SIGKILL)|fuser[[:space:]]+-[a-zA-Z]*k|chmod[[:space:]]+-R|chown[[:space:]]+-R|remove_hiberfile|--force' \
        "$REPO/big-mount" | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' || true)"
    [ -n "$hits" ] && printf '%s\n' "$hits"
    ASSERT_MSG="no repair/format/force/kill -9/recursive chmod in big-mount/"; assert_true test -z "$hits"
}

# ntfsfix is never run by the boot: repairing a volume is a person's choice
test_ntfsfix_never_at_boot() {
    begin "ntfsfix-never-at-boot"
    ASSERT_MSG="the boot script knows nothing about it"; assert_false grep -q ntfsfix "$SCRIPT_SRC"
}

# Run all
echo "========================================="
echo "Running tests against: $VERSION_LABEL"
echo "script: $SCRIPT_SRC"
echo "========================================="

test_disabled
test_ext4_label
test_no_label
test_partlabel_fallback
test_swap_skipped
test_squashfs_skipped
test_ntfs_mount
test_fat_mount
test_usb_skipped
test_hintignore_skipped
test_idempotent_already_mounted
test_collision_suffix
test_collision_stable_order
test_folder_kept_without_other_disk
test_folder_of_new_volume
test_folder_of_hostile_uuid
test_folder_and_names
test_number_kept_when_lower_is_free
test_name_lost_while_away
test_number_lost_while_away
test_folder_follows_new_label
test_folder_record_file
test_nosuid_everywhere
test_settings_mount_switch
test_settings_name_and_access
test_settings_owner
test_settings_ntfs_driver
test_settings_invalid
test_plan_output
test_mount_point_names
test_plan_matches_boot
test_compat_symlinks
test_nvme_removable_parent
test_mount_failure_no_symlink
test_disk_gone_while_mounting
test_link_leaves_recorded_folder
test_proc_mounts_prefix_match
test_slash_in_label
test_usb_rm0_transport
test_usb_rm0_tran_only
test_usb_rm0_udev_only
test_usb_rm0_idpath_only
test_usb_multi_partition
test_hotplug_nvme_thunderbolt
test_internal_nvme
test_sd_card
test_sd_card_udev_flag
test_emmc_internal
test_esata_udisks_system
test_udev_settle_then_mount
test_udev_never_ready
test_virtual_devices
test_non_filesystems
test_fstab_managed
test_device_swapped_during_scan
test_fat_regex_bug
test_exfat_options
test_generic_filesystems
test_ntfs_hibernated
test_linux_hibernated
test_ntfs_silent_readonly_fallback
test_ntfs_default_driver
test_ntfs_hibernated_readonly_fallback
test_write_protected_fallback
test_ntfs_inconsistent_unmountable
test_failed_mount_keeps_existing_dir
test_permissions_default_shared
test_permissions_owner
test_permissions_private_and_bad_value
test_dot_labels
test_unicode_label
test_quoted_label
test_label_command_substitution
test_stale_reverse_symlink
test_dry_run
test_status_and_lock
test_status_survives_timeout
test_lock_released_with_fuse_daemon
test_field_report_messages
test_mmc_name_not_cut
test_user_runs_boot_mode
test_root_terminal_run_uses_service
test_unknown_last_user
test_lock_file_unwritable
test_no_destructive_commands
test_ntfsfix_never_at_boot

echo ""
echo "========================================="
echo "$VERSION_LABEL result: $PASS passed, $FAIL failed"
if [ "$FAIL" -gt 0 ]; then
    printf "  - %s\n" "${FAILED_TESTS[@]}"
fi
echo "========================================="

# clean tmp dirs
rm -rf "$HERE"/tmp-*

exit "$FAIL"
