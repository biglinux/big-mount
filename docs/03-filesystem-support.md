# 03 — Filesystems and mount options

| Type | Boot mount |
| --- | --- |
| NTFS | `mount -t lowntfs-3g -o uid,gid,rw,noatime,exec,MASK,nodev,nosuid,nofail,x-gvfs-show` |
| FAT32, exFAT (`TYPE` containing `fat`) | `mount -o uid,gid,noatime,rw,MASK,nodev,nosuid,nofail,x-gvfs-show` |
| ext4, Btrfs, XFS, F2FS and others | `mount -o noatime,rw,nodev,nosuid,nofail,x-gvfs-show` |

`MASK` is `umask=000` unless `PERMISSIONS` in `/etc/big-mount.conf` or in a
partition's file in `/etc/big-mount.d` says otherwise (see below).

## NTFS

- **No `ntfsfix`.** The original script ran it on every boot. It sets the
  dirty bit: Windows then runs chkdsk at every start, and drivers that honor
  the bit (`ntfs3`) refuse writes. This was shown with a disposable image,
  which reported "Volume is scheduled for check" afterwards. ntfs-3g
  recovers the journal by itself (its default `recover` option).
- **Hibernation, Fast Startup, unclean shutdown.** ntfs-3g 2026.7 mounts the
  volume read-only by itself (exit 0). bigmount reads the real state back
  from `/proc/mounts`, records `ro ntfs-hibernated` when `hiberfil.sys`
  starts with the `hibr` signature, `ro ntfs-readonly` otherwise, and the
  notifier tells the user why. Versions that refuse (exit 13/14/15 of
  `ntfs-3g.probe(8)`) are retried with `ro`. `remove_hiberfile`, which would delete the Windows
  session, is never used.
- **A failed mount** removes the directory it created; a directory that
  already existed is left alone.

## Decisions

**NTFS driver: `lowntfs-3g` stays the default.** `NTFS_DRIVER` in the
settings offers `ntfs-3g` and `kernel`. Measured on
disposable images with kernel 7.3:

- The read-write `ntfs` driver of Linux 7.1+ marks the volume dirty when
  it writes to it. After a power cut or a forced reset it mounts the volume
  read-only at every boot until chkdsk runs in Windows (or `ntfsfix -d`);
  ntfs-3g mounts the same volume read-write.
- It stores the mode of each file created on Linux (WSL `$LXMOD`), and the
  mount options cannot override it: with `uid=` of one person, a file
  another account creates is `644` of that person, and its creator can no
  longer write to it. `PERMISSIONS=shared` would stop meaning shared.
- It cannot delete or rename a file with `? * < > "` in its name, which it
  creates and ntfs-3g has always accepted: `ntfs_ie_lookup(): Collation
  error` and, with `errors=remount-ro`, the whole volume becomes read-only
  (with `errors=continue` the file stays and cannot be removed). The driver's
  `windows_names` option avoids such names but also refuses `c:`, which every
  Proton prefix creates.
- `ntfs3` refuses volumes with the dirty bit set, which Fast Startup and the
  old `ntfsfix` leave behind (BigLinux blacklists it).

**Steam and Proton libraries on NTFS** work with these options: `uid`/`gid`
of the person, `exec`, symbolic links and names with `:` (a Wine prefix
creates `dosdevices/c:`). `windows_names`, which UDisks uses for external
drives, refuses those names, so a Proton prefix cannot be created there.

**Permissions of FAT/exFAT/NTFS: `umask=000` stays the default.** The
project ranks compatibility above security, and users rely on sharing
between accounts and services. Restricting is opt-in in
`/etc/big-mount.conf`:

| `PERMISSIONS=` | Options | Effect |
| --- | --- | --- |
| `shared` (default) | `umask=000` | every local account reads, writes and runs files |
| `owner` | `dmask=022,fmask=022` | only the last user who logged in writes; everyone reads (`exec` kept for Wine/Steam) |
| `private` | `umask=077` | only the last user who logged in has access |

The file is parsed as data and never sourced. Unknown values fall back to
`shared` with a journal warning, and values are printed as arguments, never
used as printf formats. It is listed in `backup=`, so edits survive upgrades.

## Observed behavior (integration tests, real UDisks2 mounts)

| Type | Result |
| --- | --- |
| ext4 owned by the user | writable |
| ext4 with a root-owned root folder | rw but no permission: case B |
| ext4 with `error_count=3` | writable with a warning; mounted `ro`: case C |
| healthy NTFS | writable (ntfs-3g) |
| hibernated NTFS | ntfs-3g mounts it `ro` by itself: case D; the image stays hibernated (nothing written) |
| FAT32, exFAT | writable |
| GPT disk with ext4 + FAT | both partitions handled; one busy partition stops the whole removal |
| ISO 9660 / SquashFS / LUKS | not testable here: the kernel lacks those modules |
