# shellcheck shell=bash
# shellcheck disable=SC2034  # BM_SETTINGS_* and the nameref are read by the scripts that source it
#
# The settings of the boot automount: which keys exist, which values they
# take, how their files are read, the folder a NAME gives, and which device
# names the helpers accept. Sourced by /usr/bin/bigmount at boot (bash
# builtins only, no process), by `bigmount --config-list`, by
# bigmount-config-helper, which writes the files, and by the root helpers.
# The files are data and are never sourced: the boot run is root.
#
#   /etc/big-mount.conf           global: AUTOMOUNT PERMISSIONS NOSUID
#                                 NTFS_DRIVER OWNER
#   /etc/big-mount.d/<UUID>.conf  one partition: MOUNT NAME READONLY
#                                 PERMISSIONS NOSUID NTFS_DRIVER OWNER
#                                 IGNORE_CASE
#
# Lines are KEY=value; blanks around the key and the value are dropped and
# "#" starts a comment. A key missing from a partition's file takes the
# global value; one missing from both takes the default below.

BM_SETTINGS_FILE=/etc/big-mount.conf
BM_SETTINGS_DIR=/etc/big-mount.d

BM_GLOBAL_KEYS="AUTOMOUNT PERMISSIONS NOSUID NTFS_DRIVER OWNER"
BM_PARTITION_KEYS="MOUNT NAME READONLY PERMISSIONS NOSUID NTFS_DRIVER OWNER IGNORE_CASE"
# Who owns the files and whether programs stored there run with special
# privileges: changed only through bigmount-access-helper, whose polkit action
# asks the password every time
BM_ACCESS_KEYS="NOSUID OWNER"

# bm_setting_default KEY: its value when no file sets it (REPLY)
bm_setting_default() {
   case "$1" in
      AUTOMOUNT | MOUNT | NOSUID) REPLY=yes ;;
      READONLY | IGNORE_CASE) REPLY=no ;;
      PERMISSIONS) REPLY=shared ;;
      # The kernel driver of Linux 7.3 cannot delete or rename a name with
      # ? * < > or ", and makes the volume read-only when asked to: names
      # ntfs-3g has always accepted
      NTFS_DRIVER) REPLY=lowntfs-3g ;;
      OWNER) REPLY=last-login ;;
      *) REPLY="" ;;
   esac
}

# bm_setting_known SCOPE KEY: SCOPE is global or partition
bm_setting_known() {
   local keys=" $BM_GLOBAL_KEYS " LC_ALL=C
   [ "$1" = partition ] && keys=" $BM_PARTITION_KEYS "
   [[ $2 =~ ^[A-Z_]+$ && $keys == *" $2 "* ]]
}

# bm_setting_valid SCOPE KEY VALUE
bm_setting_valid() {
   local LC_ALL=C bytes
   bm_setting_known "$1" "$2" || return 1
   case "$2" in
      AUTOMOUNT | MOUNT | NOSUID | READONLY | IGNORE_CASE) [[ $3 == yes || $3 == no ]] ;;
      PERMISSIONS) [[ $3 == shared || $3 == owner || $3 == private ]] ;;
      NTFS_DRIVER) [[ $3 == lowntfs-3g || $3 == ntfs-3g || $3 == kernel ]] ;;
      OWNER) [[ $3 == last-login || $3 =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] ;;
      # A folder name under /mnt (the boot turns blanks into "_"): at most
      # 200 bytes, as the boot accepts; valid UTF-8 with no control
      # character (C1 included); no "\" (the mount table writes it as \134,
      # so the folder would never look taken); no blank at either end (the
      # reader drops them); not the compatibility link /mnt/user-mount
      NAME)
         bytes=${#3}
         LC_ALL=C.UTF-8
         [[ $bytes -le 200 && $3 != . && $3 != .. && $3 != user-mount && $3 != */* && $3 != *#* && $3 != *\\* \
            && $3 != *[![:print:]]* && $3 != [[:space:]]* && $3 != *[[:space:]] && -n $3 ]]
         ;;
      *) false ;;
   esac
}

# A UUID becomes a file name: letters, digits and "-", with "-" never first,
# so it is neither an option nor the "-" --plan prints for a partition without
# one. LC_ALL=C: in
# pt_BR, [a-z] also matches accented letters
bm_uuid_valid() { local LC_ALL=C; [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,63}$ ]]; }

# bm_device_name NAME: a device path a root helper may resolve: /dev/ and
# letters, digits and ._/:+- only, no "..". LC_ALL=C as above: pkexec keeps
# the caller's LANG.
bm_device_name() { local LC_ALL=C; [[ $1 =~ ^/dev/[A-Za-z0-9._/:+-]+$ && $1 != *..* ]]; }

# bm_settings_read FILE SCOPE ARRAY: the valid settings of FILE into the
# associative ARRAY (emptied first). The lines it refused go to
# BM_SETTINGS_BAD, for the caller to report. A missing file sets nothing.
bm_settings_read() {
   local file="$1" scope="$2" line key val
   local -n parsed="$3"
   parsed=()
   BM_SETTINGS_BAD=()
   [ -r "$file" ] || return 0
   while IFS= read -r line || [ -n "$line" ]; do
      line="${line%%#*}"
      [[ $line == *[![:space:]]* ]] || continue
      key="${line%%=*}" val=""
      [[ $line == *=* ]] && val="${line#*=}"
      key="${key#"${key%%[![:space:]]*}"}" key="${key%"${key##*[![:space:]]}"}"
      val="${val#"${val%%[![:space:]]*}"}" val="${val%"${val##*[![:space:]]}"}"
      if [[ $line == *=* ]] && bm_setting_valid "$scope" "$key" "$val"; then
         parsed["$key"]="$val"
      else
         BM_SETTINGS_BAD+=("$line")
      fi
   done < "$file"
}

# bm_setting KEY: the value in force for the partition whose settings are in
# BM_PART, over the global ones in BM_GLOBAL (both filled by
# bm_settings_read), else the default (REPLY). MOUNT falls back to the global
# AUTOMOUNT.
bm_setting() {
   local global_key="$1"
   [ "$1" = MOUNT ] && global_key=AUTOMOUNT
   REPLY="${BM_PART[$1]:-${BM_GLOBAL[$global_key]:-}}"
   [ -n "$REPLY" ] || bm_setting_default "$1"
}

# bm_folder_name TEXT: the folder under /mnt that a NAME, label or GPT name
# gives, as one safe path component, or nothing (REPLY)
bm_folder_name() {
   local s="$1" LC_ALL=C
   s="${s//[\/ \\]/_}"
   s="${s//[[:cntrl:]]/_}"
   case "$s" in
      . | .. | user-mount) s="" ;;
   esac
   # NAME_MAX is 255 bytes; LC_ALL=C makes ${#s} count bytes
   [ "${#s}" -gt 200 ] && s=""
   REPLY="$s"
}

# bm_kernel_ntfs: the kernel has the read-write "ntfs" driver of Linux 7.1+.
# Older kernels name a read-only driver "ntfs" too, hence the description.
bm_kernel_ntfs() {
   [ "$(modinfo -F description ntfs 2>/dev/null)" = "NTFS read-write filesystem driver" ]
}
