# Big-Mount

Mounts the partitions of internal disks under `/mnt` at every boot, for
[BigLinux](https://www.biglinux.com.br). External, USB, SD and hot-plugged
devices are left to UDisks (Plasma, Dolphin, GNOME), and partitions listed in
`/etc/fstab` are never touched.

Its settings are changed in Big System Config, page *Disks and partitions*,
or by hand in `/etc/big-mount.conf`.

## Files

| Path | Role |
| --- | --- |
| `/usr/bin/bigmount` | the boot script |
| `/usr/lib/systemd/system/big-mount.service` | runs it once per boot, before logins |
| `/usr/share/libalpm/hooks/big-mount.hook` | enables the service on install |
| `/etc/big-mount.conf` | global settings, documented in the file |
| `/etc/big-mount.d/<UUID>.conf` | settings of one partition |
| `/etc/bigmountall-no` | when present, nothing is mounted |
| `/run/big-mount/status` | what each partition got at the last run |
| `/var/lib/big-mount/folders` | the folder each partition keeps, by UUID |

## What a run does

1. Exits if `/etc/bigmountall-no` exists; locks `/run/lock/big-mount.lock`.
2. Creates the links `/media` → `/mnt` and `/mnt/user-mount` → `/run/media`.
3. Takes the last login (SDDM, LightDM, else the first account) as the owner of
   FAT, exFAT and NTFS files, unless `OWNER` names another account.
4. Reads `blkid`, `lsblk`, `/proc/mounts` and the disk sequence numbers once,
   and asks udev about every candidate in one call, waiting once for devices
   udev has not processed yet.
5. For each partition, those with a `NAME` first, then those with a recorded
   folder, then by UUID, so folders are the same at every boot: skips it if it
   is hidden, external, in fstab or turned off; picks `/mnt/<name>`, mounts
   it, and records the real state.

Never mounted: swap, squashfs, LUKS/BitLocker/LVM/RAID members, virtual
devices (`loop`, `zram`, `dm-*`), partitions already mounted, those with
`UDISKS_IGNORE=1` (ESP, recovery), and any device that one of these marks as
external: `removable=1`, transport `usb`/`ieee1394`, a hot-plug port, an SD
card, `ID_BUS=usb`, an `ID_PATH` with `-usb-`, or `UDISKS_SYSTEM=0`.

The folder is the partition's `NAME`, else its label, else its GPT name, else
the device name. Blanks, `/`, `\` and control characters become `_`; a name
taken by another device gets a number (`Data1`). A link `/mnt/<device>` points
to the folder.

A partition keeps its folder while it asks for the same name, and nothing else
is mounted there while its disk is away. The folder itself is still there:
what is written to it goes to the system disk. Only two others may take it:

- a partition whose `NAME` asks for it;
- when it has no number and its partition has no `NAME`, one with that label and no
  folder recorded, such as the same partition formatted again, a new disk or one
  that had no label.

The partition that loses its folder gets a number and keeps it, also after that
`NAME` is removed; a `NAME` of its own brings the folder back.

The first boot after an update from a version without this record sets the
folders, so have every disk connected for it. A `NAME` corrects a wrong one.

Without a label the folder follows the device name, which changes with the order
of the disks: give such a partition a `NAME`. Two copies of a partition with the
same UUID count as one.

Every mount uses `noatime,nodev,nosuid,nofail,x-gvfs-show`, without `nosuid`
when `NOSUID=no`. FAT, exFAT and NTFS also get `uid`/`gid` of the owner and
the mask of `PERMISSIONS`. NTFS uses `lowntfs-3g` by default; a volume Windows left hibernated or marked for
checking is mounted read-only, and the reason is recorded.

While another Linux is hibernated in a swap partition, partitions are mounted
read-only: when that Linux resumes, it expects the filesystems it had open
unchanged, and writing to one damages it. Journals are not replayed either, so
the files saved last may be missing there. A Linux hibernated in a swap file,
as `biglinux-hibernate-in-swapfile-btrfs` does, in encrypted swap or in an LVM
volume that is not active yet, is not detected. Partitions in `/etc/fstab` and
external disks are not mounted by `big-mount`, so they stay writable.

## Status file

`/run/big-mount/status` has one tab-separated line per partition:

```text
DEVICE  UUID  MOUNTPOINT  STATE  REASON
```

`STATE` is `rw`, `ro` or `failed`. `REASON` is `-`, `readonly-setting`,
`readonly-fallback`, `linux-hibernated`, `ntfs-hibernated`, `ntfs-unclean`,
`ntfs-inconsistent`, `ntfs-readonly` or `mount-exit-N`.

## Commands

```console
$ sudo systemctl restart big-mount   # mount now
$ bigmount --dry-run                 # what a boot would do
$ bigmount --plan                    # one line per partition: plan DEV UUID DECISION MOUNTPOINT
$ journalctl -b -u big-mount         # what the last run did
```

`DECISION` is `mount`, `disabled`, `fstab`, `external`, `hidden` or
`no-udev`.

## Tests

```console
$ bash tests/run-tests.sh new
```

Every system command is replaced by a stub in `tests/stubs`, and every path
by one under a scratch folder, so no disk is touched. `old` runs the same
cases against the original script in `tests/bigmount.old.sh`.

## License

GPL-3.0-or-later.
