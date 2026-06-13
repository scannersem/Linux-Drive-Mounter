# Linux Drive Mounter

A Windows tool that scans every attached drive, identifies its filesystem
(including Linux filesystems Windows can't normally see — **ext2/3/4, xfs,
btrfs, swap** — as well as **NTFS/FAT/exFAT/ReFS**), and lets you
**mount / unmount** any partition with **full read/write** access from a
simple GUI.

## How it works

- **Scanning & detection** — enumerates physical disks and partitions and,
  for anything Windows doesn't recognise, reads the raw partition superblock
  to identify the Linux filesystem by its magic number. No third-party driver
  needed just to *see* the disks.
- **Mounting Linux filesystems** — delegated to **WSL2** (`wsl --mount`),
  which gives genuine read/write access. The volume appears under
  `\\wsl$\<distro>\mnt\wsl\PHYSICALDRIVE<n>p<m>` and the tool can open it in
  Explorer for you.
- **Mounting Windows filesystems** — assigns a free drive letter (e.g. `E:\`).

## Requirements

- Windows 10/11, Windows PowerShell 5.1 (built in).
- **Administrator** rights — the tool auto-elevates (UAC prompt on launch).
- For Linux filesystems: **WSL2 with a distro**. One-time setup:

  ```powershell
  wsl --install            # installs WSL2 (reboot when prompted)
  wsl --install -d Ubuntu  # if no distro got installed automatically
  ```

  The top banner in the app tells you whether WSL2 is ready.

## Usage

Double-click **`Launch.cmd`** (or run the `.ps1` directly). Then:

1. Pick a partition in the list.
2. **Mount** / **Unmount** / **Open in Explorer**. **Refresh** re-scans.

## Notes & limits

- `wsl --mount` mounts a whole physical disk to WSL, so the Windows host
  releases that disk while it's mounted. The OS/boot disk cannot be mounted
  this way (Windows is using it).
- Mounting a single partition still attaches the parent disk to WSL;
  **Unmount** detaches the disk again with `wsl --unmount`.
- Linux filesystem detection covers ext2/3/4, xfs, btrfs and swap. Other
  exotic filesystems show as `Unknown` and aren't mountable here.
- Everything runs from these script files — nothing is installed.
