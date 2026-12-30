# Proposal: mirror scratchpool's metadata vdev

**Status:** Proposed, nothing executed · **Date:** 2026-12-30 · **Host:** waiter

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

The test doesn't cover partitioning a live disk, or how long attaching takes at this size.

## Steps

**Before starting:** `scratchpool` has finished a scrub with no unresolved errors, no
`scratch-overflow` run is active, and `who` and `llm-gpus` show nothing that would
suffer from the extra disk load.

1. **Describe the layout in git.** In `nix/hosts/waiter/disko-config.nix`, add a 128G
   `special-b` partition to each NVMe, labelled `nvmeN-special-b`, and change
   `topology.special` to four `mode = "mirror"` entries. disko does not run on deploy,
   so merging this changes nothing on the live disks.
2. **Create the partitions.** On each drive, add one 128 GiB partition in the free space
   at the end, with the matching label. Address drives by `/dev/disk/by-id`, back up
   each partition table first, and compare the existing four entries before and after.
3. **Attach one mirror at a time**, checking `zpool status` after each:

   ```bash
   sudo zpool attach -w scratchpool <existing special device> \
     /dev/disk/by-partlabel/nvme1-special-b
   ```

   Take the existing device's name exactly as `zpool status` prints it.
4. **Scrub** `scratchpool` and confirm there are no errors.
5. **Update the docs** that describe the stripe: `scratch-greenfield.md`,
   `waiter-topology.md` and the comments in `disko-config.nix`.

## Risk

| Risk | Handling |
|---|---|
| Partitioning the wrong place on a disk that also holds the OS pool | The main risk. Use by-id paths, back up the table, and do one drive at a time with both pools checked in between |
| `zpool add` typed instead of `zpool attach` | `add` would create another unmirrored special device. Paste the reviewed command rather than typing it |
| Attach slows `/scratch` | Do it in a quiet period. `zpool detach` on the new partition undoes a completed or running attach |
| A drive drops during the work | Mirrors already attached stay protected; the rest are exposed as they are today |

## Decision needed

Approve the four-mirror layout, and pick a quiet period for steps 2 to 4.
