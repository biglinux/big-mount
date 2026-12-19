# shellcheck shell=bash
#
# bigmount --config-list: what the settings page shows, as one JSON object.
# Runs as the person, without root. The decision for each partition comes
# from `bigmount --plan`, which runs the boot code itself, and the settings
# from settings.sh, so the page never judges a partition differently from
# the boot. Loaded on demand, after lib.sh, which sources settings.sh.

bm_cmd_config_list() {
   local line dev uuid decision mp f
   local state reason first=1
   # Keyed by device; a partition that is not connected has the key "-"
   local -A LB_PK LB_MODEL LB_LABEL LB_PARTLABEL LB_FSTYPE LB_SIZE LB_MPS ST_STATE ST_REASON ST_MP SEEN
   local -A BM_GLOBAL BM_PART

   # Disks and partitions in one call; the model is the whole disk's
   while IFS= read -r line; do
      bm_parse_pairs "$line"
      dev="${KV[NAME]}"
      [ -n "$dev" ] || continue
      LB_PK[$dev]="${KV[PKNAME]}" LB_MODEL[$dev]="${KV[MODEL]}" LB_LABEL[$dev]="${KV[LABEL]}" LB_PARTLABEL[$dev]="${KV[PARTLABEL]}"
      LB_FSTYPE[$dev]="${KV[FSTYPE]}" LB_SIZE[$dev]="${KV[SIZE]}" LB_MPS[$dev]="${KV[MOUNTPOINTS]}"
   done < <(lsblk -P -b -p -o NAME,PKNAME,MODEL,LABEL,PARTLABEL,FSTYPE,SIZE,MOUNTPOINTS 2>/dev/null)

   # What the boot run did with each partition
   if [ -r "$BM_STATUS_FILE" ]; then
      while IFS=$'\t' read -r dev _ mp state reason; do
         [[ $dev == /dev/* ]] || continue
         ST_STATE[$dev]="$state" ST_REASON[$dev]="$reason" ST_MP[$dev]="$mp"
      done < "$BM_STATUS_FILE"
   fi

   bm_settings_read "$BM_SETTINGS_FILE" global BM_GLOBAL
   printf '{"version":1,'
   bm_config_global_json
   printf ',"users":['
   bm_config_users_json
   printf '],"partitions":['
   while IFS=$'\t' read -r line dev uuid decision mp; do
      if [ "$line" != plan ] || ! bm_uuid_valid "$uuid"; then continue; fi
      [ "$decision" = mount ] || mp=""
      SEEN[$uuid]=1
      bm_config_partition_json "$dev" "$uuid" "$decision" "$mp"
   done < <(bash "$BM_LIB_DIR/../../bin/bigmount" --plan 2>/dev/null)
   # Settings kept for partitions that are not connected now
   for f in "$BM_SETTINGS_DIR"/*.conf; do
      [ -f "$f" ] || continue
      uuid="${f##*/}" uuid="${uuid%.conf}"
      if ! bm_uuid_valid "$uuid" || [ -n "${SEEN[$uuid]:-}" ]; then continue; fi
      bm_config_partition_json - "$uuid" absent ""
   done
   printf ']}\n'
}

# The computer's facts and the global settings, in force and as stored: the
# first members of --config-list. Reads BM_GLOBAL of bm_cmd_config_list.
bm_config_global_json() {
   local key sep
   local -A BM_PART=()
   bm_jb automount_disabled_by_file "$([ -e /etc/bigmountall-no ] && echo 1)"
   printf ','
   bm_jb service_enabled "$(systemctl is-enabled --quiet big-mount.service 2>/dev/null && echo 1)"
   printf ','
   bm_jb kernel_ntfs "$(bm_kernel_ntfs && echo 1)"
   printf ',"global":{'
   sep=""
   for key in $BM_GLOBAL_KEYS; do
      bm_setting "$key"
      printf '%s' "$sep"; bm_jo_inner "$key" "$REPLY"; sep=","
   done
   printf '},"global_stored":{'
   sep=""
   for key in $BM_GLOBAL_KEYS; do
      [ -n "${BM_GLOBAL[$key]:-}" ] || continue
      printf '%s' "$sep"; bm_jo_inner "$key" "${BM_GLOBAL[$key]}"; sep=","
   done
   printf '}'
}

# The accounts of people (UID_MIN..UID_MAX of /etc/login.defs), for OWNER:
# the elements of the "users" array
bm_config_users_json() {
   local key value name u full sep="" uid_min=1000 uid_max=60000
   if [ -r /etc/login.defs ]; then
      while read -r key value _; do
         case "$key" in
            UID_MIN) [[ $value =~ ^[0-9]+$ ]] && uid_min="$value" ;;
            UID_MAX) [[ $value =~ ^[0-9]+$ ]] && uid_max="$value" ;;
         esac
      done < /etc/login.defs
   fi
   while IFS=: read -r name _ u _ full _; do
      [[ $u =~ ^[0-9]+$ ]] && [ "$u" -ge "$uid_min" ] && [ "$u" -le "$uid_max" ] || continue
      bm_setting_valid partition OWNER "$name" || continue
      printf '%s{' "$sep"; bm_jo_inner name "$name" full_name "${full%%,*}"; printf ','; bm_jn uid "$u"; printf '}'
      sep=","
   done < <(getent passwd)
}

# One partition of --config-list: DEV ("-" when not connected) UUID DECISION
# MOUNTPOINT. Reads the LB_*, ST_* and BM_GLOBAL arrays and "first" of
# bm_cmd_config_list.
bm_config_partition_json() {
   local dev="$1" disk="$1" n=0 m json_mps="" s="" key present=1
   [ "$dev" = - ] && present=0
   while [ -n "${LB_PK[$disk]:-}" ] && [ "$n" -lt 8 ]; do disk="${LB_PK[$disk]}"; n=$((n + 1)); done
   bm_settings_read "$BM_SETTINGS_DIR/$2.conf" partition BM_PART
   [ "$first" = 1 ] || printf ','
   first=0
   printf '{'
   bm_jo_inner uuid "$2" device "${dev#-}" label "${LB_LABEL[$dev]:-}" partlabel "${LB_PARTLABEL[$dev]:-}" fstype "${LB_FSTYPE[$dev]:-}" \
      disk "${disk#-}" model "${LB_MODEL[$disk]:-}" decision "$3" planned_mountpoint "$4"
   printf ','; bm_jn size "${LB_SIZE[$dev]:-}"
   printf ','; bm_jb present "$present"
   while IFS= read -r m; do
      [ -n "$m" ] || continue
      bm_js "$m"; json_mps+="$s$REPLY"; s=","
   done <<< "${LB_MPS[$dev]:-}"
   printf ',"mountpoints":[%s],"status":' "$json_mps"
   # The boot's word holds while the partition is still where it was put (a
   # failure, while it is not mounted at all)
   if [ -n "${ST_STATE[$dev]:-}" ] && { [ "${ST_STATE[$dev]}" = failed ] && [ -z "${LB_MPS[$dev]:-}" ] \
      || [[ $'\n'"${LB_MPS[$dev]:-}"$'\n' == *$'\n'"${ST_MP[$dev]}"$'\n'* ]]; }; then
      bm_jo state "${ST_STATE[$dev]}" reason "${ST_REASON[$dev]:--}"
   else
      printf 'null'
   fi
   printf ',"settings":{'
   s=""
   for key in $BM_PARTITION_KEYS; do
      [ -n "${BM_PART[$key]:-}" ] || continue
      printf '%s' "$s"; bm_jo_inner "$key" "${BM_PART[$key]}"; s=","
   done
   printf '},"effective":{'
   s=""
   for key in $BM_PARTITION_KEYS; do
      if [ "$key" = NAME ]; then REPLY="${BM_PART[NAME]:-}"; else bm_setting "$key"; fi
      printf '%s' "$s"; bm_jo_inner "$key" "$REPLY"; s=","
   done
   printf '}}'
}
