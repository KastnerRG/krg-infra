# Mirror scratchpool's metadata vdev

**Status:** Approved 2026-12-30; layout in git, live conversion not done yet · **Date:** 2026-12-30 · **Host:** waiter

## Problem

`scratchpool` keeps its metadata on a *special* vdev striped across one 128 GiB
partition on each of the four NVMe drives, with no redundancy. If any one of them is
lost, the whole pool is offline. That happened on 2026-12-26: one drive dropped off the
PCIe bus and `/scratch` was suspended for four days.

The striped HDDs are a deliberate choice (capacity over redundancy, and the data is
regenerable). The metadata stripe adds four more drives that can each take the pool
down, for data that takes up very little space.

## Recommendation

Add a second 128 GiB partition to each NVMe drive and attach it as a mirror of another
drive's special partition. The result is four 2-way mirrors:

| Mirror | Existing partition | New partition on |
|---|---|---|
| 1 | nvme0 `special` | nvme1 |
| 2 | nvme1 `special` | nvme0 |
| 3 | nvme2 `special` | nvme3 |
| 4 | nvme3 `special` | nvme2 |

(Drive names are the ones in `disko-config.nix`, not the kernel's.)

- **Any one NVMe can fail** and `/scratch` stays online, degraded. Two can fail if they
  are not a pair.
- **Nothing is removed or moved.** Each drive has 796 GiB unpartitioned, so the new
  partitions don't touch the existing ones. The unpartitioned reserve for SSD endurance
  drops to 668 GiB per drive.
- **Metadata capacity stays at 512 GiB.**
- **No planned downtime.** `/scratch` stays mounted.
- **Still a single point of failure:** either HDD.

### Alternatives

| Option | Why not |
|---|---|
| Rearrange the existing four partitions into 2× 2-way mirrors | Doesn't fit. Metadata already uses about 255 GiB, and this layout would hold about 254 GiB. It also needs two vdev removals first |
| Rebuild the pool with disko | Destroys about 26 TiB of scratch data for the same result |
| Leave it as is | Any NVMe dropout takes `/scratch` down again |

## Tested

In a NixOS VM with waiter's ZFS version (2.4.5), using small file-backed pools in the
same shape:

- Current layout, one special device missing: `zpool import` fails.
- After attaching the four mirrors in place, both special devices of one drive missing:
  the pool imports DEGRADED, every file's checksum matches, and writes work.
- Drive returned: the pool goes back to ONLINE and a scrub finds no data errors.

A second VM test ran steps 2 to 4 below on GPT disks laid out like waiter's, with both pools
imported and the ESPs mounted: the existing partition entries were unchanged, the new
partition appeared without a reboot, and both pools were healthy with matching checksums
after the attaches, a detach and re-attach, and a reboot.

Neither test shows how long attaching takes at this size.

## Steps

**Before starting:** `scratchpool` has finished a scrub with no unresolved errors, and `who`
and `llm-gpus` show nothing that would suffer from the extra disk load. Preferably no
`scratch-overflow` run is active: attaching works alongside one, but slower. Run everything
as root on waiter, one block at a time.

1. **Describe the layout in git** (done with this file's status change). disko does not
   run on deploy, so merging it changes nothing on the live disks.
2. **Create the partitions**, one drive at a time. `sfdisk --append` only adds an entry
   after the last one. Set `N` and `S` from this table, run the block, then move on:

   | N | S (drive serial) |
   |---|---|
   | 0 | `2422E8B625F2` |
   | 1 | `2422E8B62604` |
   | 2 | `2422E8B6261C` |
   | 3 | `2422E8B6267C` |

   ```bash
   N=0 S=2422E8B625F2
   D=/dev/disk/by-id/nvme-CT4000T700SSD3_$S
   mkdir -p /persist/special-mirror && cd /persist/special-mirror
   sfdisk -d $D | tee nvme$N.before | grep "nvme$N-special"   # must print one line: right drive

   echo "size=268435456, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name=\"nvme$N-special-b\"" \
     | sfdisk --append --no-reread $D
   udevadm settle
   [ -b /dev/disk/by-partlabel/nvme$N-special-b ] || { partx -a --nr 5 $D; udevadm settle; }

   sfdisk -d $D > nvme$N.after; diff nvme$N.before nvme$N.after   # exactly one ">" line, no "<"
   lsblk -o NAME,SIZE,PARTLABEL $D                                # partition 5, 128G
   zpool status -x                                                # nothing new
   ```

   sfdisk prints "Re-reading the partition table failed: Device or resource busy". That is
   expected on a disk in use; the check that matters is that partition 5 shows in `lsblk`.
   If the `diff` shows anything else, stop: `sfdisk --no-reread --force $D < nvme$N.before`
   puts the old table back.
3. **Attach one mirror at a time**, checking `zpool status scratchpool` after each. The
   existing half is named by its ZFS GUID, because the names `zpool status` prints can
   change after a reboot:

   ```bash
   attach() {  # attach <existing drive N> <drive N holding the new half>
     local g; g=$(zdb -l /dev/disk/by-partlabel/nvme$1-special | awk '$1=="guid:"{print $2; exit}')
     [ -n "$g" ] && zpool attach -w scratchpool "$g" /dev/disk/by-partlabel/nvme$2-special-b
   }
   attach 0 1
   attach 1 0
   attach 2 3
   attach 3 2
   ```

   To undo one: `zpool detach scratchpool /dev/disk/by-partlabel/nvme<N>-special-b`.
4. **Scrub** `scratchpool` and confirm there are no errors.
5. **Update the docs** that describe the stripe: `scratch-greenfield.md`,
   `waiter-topology.md`, `CLAUDE.md`, and this file's status.

## Risk

| Risk | Handling |
|---|---|
| Partitioning the wrong place on a disk that also holds the OS pool | The main risk. Use by-id paths, back up the table, and do one drive at a time with both pools checked in between |
| `zpool add` typed instead of `zpool attach` | `add` would create another unmirrored special device. Paste the reviewed command rather than typing it |
| Attach slows `/scratch` | Do it in a quiet period. `zpool detach` on the new partition undoes a completed or running attach |
| A drive drops during the work | Mirrors already attached stay protected; the rest are exposed as they are today |
