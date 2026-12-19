#!/bin/bash
# shellcheck disable=SC2016  # bash -c '...$1' snippets
# Tests for the settings of the boot automount: bigmount-config-helper, which
# writes them for the settings page, and `bigmount --config-list`, which shows
# them. Both run from a copy of the package tree whose settings live in a
# scratch folder, so /etc is never read or written; the helper's root check
# and lock are pointed there too.
#
# Usage: tests/config-tests.sh

set -u
export LC_ALL=C.UTF-8

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(dirname "$HERE")"
WORK="$(mktemp -d)"
trap 'rm -rf -- "${WORK:?}"' EXIT

PASS=0 FAIL=0 FAILED=()
check() {
    local msg="$1"; shift
    if "$@"; then PASS=$((PASS + 1)); printf '  \033[32m✓\033[0m %s\n' "$msg"
    else FAIL=$((FAIL + 1)); FAILED+=("$msg"); printf '  \033[31m✗\033[0m %s\n' "$msg"; fi
}
eq() { [ "$1" = "$2" ] || { printf '      got: [%s]\n expected: [%s]\n' "$1" "$2"; return 1; }; }
begin() { echo "— $1"; }

# The package tree, with every settings path under $WORK/etc
T="$WORK/tree"
mkdir -p "$T/usr/bin" "$WORK/etc" "$WORK/lock"
cp -R "$REPO/big-mount/usr/lib" "$T/usr/"
cp "$REPO/big-mount/usr/bin/bigmount" "$T/usr/bin/"
sed -i -e "s|/etc/big-mount.conf|$WORK/etc/big-mount.conf|" -e "s|/etc/big-mount.d|$WORK/etc/big-mount.d|" \
    "$T/usr/lib/big-mount/settings.sh"
H="$T/usr/lib/big-mount/bigmount-config-helper"
# systemctl is a stub that records its arguments
mkdir -p "$WORK/stub"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/systemctl.log"\n' "$WORK" > "$WORK/stub/systemctl"
chmod +x "$WORK/stub/systemctl"
sed -i -e "s|^BM_LIB=.*|BM_LIB=$T/usr/lib/big-mount|" -e 's|^\[ "\$EUID" -eq 0 \] |true |' \
    -e "s|/run/lock/big-mount-settings.lock|$WORK/lock/settings.lock|" \
    -e "s|^export PATH=.*|export PATH=$WORK/stub:/usr/bin:/bin|" -e "s|/etc/bigmountall-no|$WORK/etc/bigmountall-no|" "$H"
helper() { "$H" "$@" >"$WORK/out" 2>&1; }
# The access helper of the package, pointed at this tree's settings helper
A="$T/usr/lib/big-mount/bigmount-access-helper"
sed -i "s|/usr/lib/big-mount/bigmount-config-helper|$H|" "$A"
access() { "$A" "$@" >"$WORK/out" 2>&1; }
CONF="$WORK/etc/big-mount.conf"
PDIR="$WORK/etc/big-mount.d"

echo "========================================="
echo "Settings tests"
echo "========================================="

begin "helper: global settings keep the file's comments"
printf '%s\n' "# BigLinux defaults" "PERMISSIONS = owner   # for the family" "PERMISSIONS=private" "" "# end" > "$CONF"
access set global PERMISSIONS=shared NOSUID=no
check "exit 0" test "$?" -eq 0
check "comments (also after a key), blank line and order kept; duplicate dropped; new key last" \
    eq "$(cat "$CONF")" "$(printf '%s\n' "# BigLinux defaults" "PERMISSIONS=shared # for the family" "" "# end" "NOSUID=no")"
access set global NOSUID=
check "KEY= removes it" bash -c '! grep -q NOSUID "$1"' _ "$CONF"
check "the file stays readable by every account" eq "$(stat -c %a "$CONF")" 644

begin "helper: partition settings"
access set 38CE9483CE943AD8 "NAME=Meus Jogos" MOUNT=no OWNER=bruno
check "exit 0" test "$?" -eq 0
check "keys in a fixed order, after a header" \
    eq "$(grep -v '^#' "$PDIR/38CE9483CE943AD8.conf")" "$(printf '%s\n' "MOUNT=no" "NAME=Meus Jogos" "OWNER=bruno")"
access set 38CE9483CE943AD8 MOUNT= NAME= OWNER=
check "removing every key removes the file" test ! -e "$PDIR/38CE9483CE943AD8.conf"
helper set AB12-CD34 READONLY=yes
helper reset AB12-CD34
check "reset removes the partition's file" test ! -e "$PDIR/AB12-CD34.conf"

begin "helper: a file edited by hand keeps its comments and lines"
printf '%s\n' "# my games disk" "NAME = Jogos   # do not change" "MOUNT=yes" "SOMETHING=odd" > "$PDIR/HAND-1.conf"
helper set HAND-1 NAME=Games READONLY=yes MOUNT=
check "exit 0" test "$?" -eq 0
check "comment, trailing comment and unknown line kept; removed key gone; new key last" \
    eq "$(cat "$PDIR/HAND-1.conf")" "$(printf '%s\n' "# my games disk" "NAME=Games # do not change" "SOMETHING=odd" "READONLY=yes")"
helper reset HAND-1

begin "helper: OWNER and NOSUID only through the access helper"
for change in "NOSUID=no" "OWNER=bruno" "NOSUID=" "MOUNT=no OWNER=bruno"; do
    read -r -a kv <<< "$change"
    helper set AB12-CD34 "${kv[@]}"
    check "settings helper refuses $change: exit 5" test "$?" -eq 5
done
check "  ... and writes nothing" test ! -e "$PDIR/AB12-CD34.conf"
access set AB12-CD34 OWNER=bruno READONLY=yes
check "access helper writes them" eq "$(grep -v '^#' "$PDIR/AB12-CD34.conf")" "$(printf '%s\n' "READONLY=yes" "OWNER=bruno")"
helper reset AB12-CD34
check "reset of a partition with OWNER refused: exit 5" test "$?" -eq 5
check "  ... and the file stays" test -e "$PDIR/AB12-CD34.conf"
access reset AB12-CD34
check "access helper resets it" test ! -e "$PDIR/AB12-CD34.conf"
# A reset that waits on the lock while the access helper writes OWNER
helper set AB12-CD34 READONLY=yes
exec 8>"$WORK/lock/settings.lock"
flock 8
helper reset AB12-CD34 & reset_pid=$!
sleep 0.3
printf '%s\n' "READONLY=yes" "OWNER=maria" > "$PDIR/AB12-CD34.conf"
flock -u 8
exec 8>&-
wait "$reset_pid"
check "reset checks the file under the lock: exit 5" test "$?" -eq 5
check "  ... and OWNER stays" grep -qx "OWNER=maria" "$PDIR/AB12-CD34.conf"
access reset AB12-CD34

begin "helper: the shipped big-mount.conf"
cp "$REPO/big-mount/etc/big-mount.conf" "$CONF"
"$A" set global NOSUID=no PERMISSIONS=owner > "$WORK/out" 2> "$WORK/err"
check "exit 0" test "$?" -eq 0
check "nothing on stderr" test ! -s "$WORK/err"
check "every comment kept" eq "$(grep -c '^#' "$CONF")" "$(grep -c '^#' "$REPO/big-mount/etc/big-mount.conf")"
check "the two keys set once" eq "$(grep -E '^(NOSUID|PERMISSIONS)=' "$CONF" | sort | tr '\n' ' ')" "NOSUID=no PERMISSIONS=owner "
: > "$CONF"

begin "helper: what it writes, the boot reads back"
helper set AB12-CD34 "NAME=Jogos  Steam" NTFS_DRIVER=kernel IGNORE_CASE=yes
# shellcheck source=../big-mount/usr/lib/big-mount/settings.sh
. "$T/usr/lib/big-mount/settings.sh"
declare -A BACK
bm_settings_read "$PDIR/AB12-CD34.conf" partition BACK
check "NAME kept whole" eq "${BACK[NAME]}" "Jogos  Steam"
check "every line valid" eq "${#BM_SETTINGS_BAD[@]}" 0
check "three settings" eq "${#BACK[@]}" 3

begin "helper: refuses bad input and writes nothing"
before="$(cat "$PDIR/AB12-CD34.conf")"
for args in "set ../../etc/x MOUNT=no" "set - MOUNT=no" "set -AB12 MOUNT=no" "set AB12-CD34 MOUNT=maybe" "set AB12-CD34 AUTOMOUNT=no" \
    "set global MOUNT=no" "set AB12-CD34 NAME=a/b" "set AB12-CD34 NAME=.." "set AB12-CD34 OWNER=Root" \
    "set AB12-CD34 PERMISSIONS=shared garbage" "set AB12-CD34" "reset global" "chmod AB12-CD34" \
    "set global =yes" "set global automount=no"; do
    read -ra a <<< "$args"
    helper "${a[@]}"
    check "exit 2: $args" test "$?" -eq 2
done
helper set global "AUTOMOUNT PERMISSIONS=no"
check "exit 2: a key made of two keys" test "$?" -eq 2
for name in 'a\b' '   ' ' lead' 'trail ' user-mount $'x\xffy' $'x\xc2\x85y'; do
    helper set AB12-CD34 "NAME=$name"
    rc=$?
    check "exit 2: NAME=$(printf %q "$name")" test "$rc" -eq 2
done
helper set AB12-CD34 'NAME=Jogos é 日本'
check "NAME with accents and CJK: exit 0" test "$?" -eq 0
helper set AB12-CD34 "NAME=$(printf 'ã%.0s' {1..101})"
check "NAME over 200 bytes (101 × ã): exit 2" test "$?" -eq 2
helper set AB12-CD34 "NAME=$(printf 'ã%.0s' {1..100})"
check "NAME of exactly 200 bytes: exit 0" test "$?" -eq 0
helper set AB12-CD34 "NAME=Jogos  Steam"
helper set AB12-CD34 $'NAME=two\nlines'
check "exit 2: a NAME with a line break" test "$?" -eq 2
helper set AB12-CD34 MOUNT=no 'NAME=bad#name'
check "exit 2 when one of several is bad" test "$?" -eq 2
check "the partition's file is unchanged" eq "$(cat "$PDIR/AB12-CD34.conf")" "$before"
check "no stray file was created" eq "$(find "$WORK/etc" -type f | sort | tr '\n' ' ')" "$CONF $PDIR/AB12-CD34.conf "
check "no temporary file left" test -z "$(find "$WORK/etc" -name '.big-mount.*')"

begin "helper: one folder per NAME"
helper set 1111-2222 "NAME=Jogos__Steam"
check "a NAME giving another partition's folder: exit 2" test "$?" -eq 2
check "  ... the message names that partition" grep -q AB12-CD34 "$WORK/out"
check "  ... and nothing is written" test ! -e "$PDIR/1111-2222.conf"
helper set AB12-CD34 "NAME=Jogos  Steam" READONLY=no
check "the partition keeps its own NAME: exit 0" test "$?" -eq 0
helper set 1111-2222 NAME=Outro
check "a free folder: exit 0" test "$?" -eq 0
helper reset 1111-2222

begin "helper: a settings path that is not a file"
mkdir -p "$PDIR/DIRX.conf"
helper set DIRX MOUNT=no
check "a folder in place of the file: exit 1" test "$?" -eq 1
check "  ... and nothing written into it" test -z "$(ls -A "$PDIR/DIRX.conf")"
rmdir "$PDIR/DIRX.conf"

begin "helper: the lock is private"
helper set AB12-CD34 MOUNT=yes
check "lock mode 600, whatever the caller's umask" eq "$(stat -c %a "$WORK/lock/settings.lock")" 600

begin "helper: turn-on"
touch "$WORK/etc/bigmountall-no"
helper turn-on
check "exit 0" test "$?" -eq 0
check "enables the service" eq "$(cat "$WORK/systemctl.log")" "enable big-mount.service"
check "removes /etc/bigmountall-no" test ! -e "$WORK/etc/bigmountall-no"
helper turn-on extra
check "turn-on takes no argument: exit 2" test "$?" -eq 2

begin "helper: never writes through a link"
mv "$PDIR" "$WORK/elsewhere"; ln -s "$WORK/elsewhere" "$PDIR"
helper set AB12-CD34 MOUNT=no
check "a linked settings folder: exit 1" test "$?" -eq 1
rm "$PDIR"; mv "$WORK/elsewhere" "$PDIR"

begin "helper: needs root"
check "refuses to run without root" bash -c '"$1" set global AUTOMOUNT=no 2>/dev/null; [ "$?" -eq 1 ]' _ "$REPO/big-mount/usr/lib/big-mount/bigmount-config-helper"

begin "--config-list"
access set global AUTOMOUNT=no OWNER=nosuchuser9
helper set 0000-ABSENT MOUNT=yes READONLY=yes
"$T/usr/bin/bigmount" --config-list > "$WORK/list.json" 2>"$WORK/list.err"
check "exit 0" test "$?" -eq 0
check "valid JSON" python3 -I -c 'import json,sys; json.load(open(sys.argv[1]))' "$WORK/list.json"
cat > "$WORK/check.py" <<'EOF'
import json, sys
d = json.load(open(sys.argv[1]))
g = d["global"]
assert d["version"] == 1
assert g == {"AUTOMOUNT": "no", "PERMISSIONS": "shared", "NOSUID": "yes", "NTFS_DRIVER": "lowntfs-3g", "OWNER": "nosuchuser9"}, g
assert isinstance(d["kernel_ntfs"], bool), d
assert d["global_stored"] == {"AUTOMOUNT": "no", "OWNER": "nosuchuser9"}, d["global_stored"]
absent = [p for p in d["partitions"] if p["uuid"] == "0000-ABSENT"]
assert len(absent) == 1, absent
p = absent[0]
assert p["present"] is False and p["decision"] == "absent" and p["device"] == "" and p["status"] is None, p
assert p["settings"] == {"MOUNT": "yes", "READONLY": "yes"}, p["settings"]
e = p["effective"]
assert e["MOUNT"] == "yes" and e["READONLY"] == "yes" and e["OWNER"] == "nosuchuser9" and e["NAME"] == "", e
for q in d["partitions"]:
    assert q["decision"] in {"mount", "disabled", "fstab", "external", "hidden", "no-udev", "absent"}, q
    assert set(q["effective"]) == {"MOUNT", "NAME", "READONLY", "PERMISSIONS", "NOSUID", "NTFS_DRIVER", "OWNER", "IGNORE_CASE"}
    assert q["planned_mountpoint"] == "" or q["decision"] == "mount", q
    assert q["present"] is (q["decision"] != "absent")
assert isinstance(d["service_enabled"], bool) and isinstance(d["automount_disabled_by_file"], bool)
for u in d["users"]:
    assert isinstance(u["uid"], int) and u["name"]
EOF
check "the contract of the settings page" python3 -I "$WORK/check.py" "$WORK/list.json"

begin "--config-list: the boot's state only while it still holds"
cat > "$WORK/status.sh" <<'EOF'
# $1 tree, $2 boot state, $3 boot folder, $4 folders mounted now (one per line)
export BIGMOUNT_LIB="$1/usr/lib/big-mount"
. "$BIGMOUNT_LIB/cli.sh"
bm_load config.sh
declare -A LB_PK=() LB_MODEL=() LB_LABEL=() LB_PARTLABEL=() LB_FSTYPE=() LB_SIZE=() LB_MPS=([/dev/sdz1]="$4")
declare -A ST_STATE=([/dev/sdz1]="$2") ST_REASON=([/dev/sdz1]=ntfs-hibernated) ST_MP=([/dev/sdz1]="$3")
declare -A BM_GLOBAL=() BM_PART=()
first=1
bm_config_partition_json /dev/sdz1 ZZ-1 mount /mnt/Win
EOF
state_of() {
    bash "$WORK/status.sh" "$T" "$@" \
        | python3 -I -c 'import json,sys; s=json.load(sys.stdin)["status"]; print(s["state"] if s else "null")'
}
check "still mounted there: the boot's state" eq "$(state_of ro /mnt/Win /mnt/Win)" ro
check "unmounted since: no state" eq "$(state_of ro /mnt/Win "")" null
check "mounted elsewhere now: no state" eq "$(state_of ro /mnt/Win /run/media/u/Win)" null
check "failed and still not mounted: failed" eq "$(state_of failed /mnt/Win "")" failed
check "failed but mounted since: no state" eq "$(state_of failed /mnt/Win /run/media/u/Win)" null

echo
echo "========================================="
echo "config result: $PASS passed, $FAIL failed"
echo "========================================="
[ "$FAIL" -eq 0 ] || { printf '  - %s\n' "${FAILED[@]}"; exit 1; }
