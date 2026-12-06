# Storage (read-only survey of the SM-X400, 2026-11-24)

Measured:
- `system.raw` takes 8 GB on the tablet (`adb push` does not keep the sparse file); the content is 3 GB (784678 of 2097152 blocks); `zstd -3` of the whole image: 1.15 GB.
- Kernel: `EROFS=y` with lz4/lz4hc (no LZMA/deflate), `F2FS=y`, `OVERLAY=y` (no index/metacopy/redirect); no SQUASHFS, BTRFS, XFS, zswap. `mkfs.erofs`/`fsck.erofs` are in `/system/bin`; on the PC only `mksquashfs` and `zstd` (apt: `erofs-utils`).
- f2fs refuses to be an overlay upper layer (read from 5.15 sources, not seen in dmesg): userdata has `casefold` + UTF-8, so every dentry gets `d_hash`/`d_compare`, which `ovl_dentry_weird` rejects. A directory of /data cannot be the upper layer; an ext4 file in a loop is the way (as now).
- Direct I/O works for loops here (Android's own loops over f2fs show `loop/dio=1`).
- zram swap 8 GB (745 MB used), PSI ~0: there is more swap than used. `persist.img`: 1.07 GB real, `discard` on, mount 24 of 26 (forced fsck every 26), 2.1 GB written so far. `e2fsck -p` without `-f` only reads the clean flag.

Ranking:
1. **EROFS lz4hc for the image** (8 GB -> ~1.5-2 GB, estimate, not measured): `mkfs.erofs -zlz4hc,12 -C65536 -b4096 -T0 out/<image>.erofs <mounted ro tree>`; no `-Eztailpacking`/`-Efragments` (newer than 5.15). `guest_prepare.sh`: `mount -t erofs -o ro` instead of ext4; `deploy.sh`: IMG is the .erofs. Check on the PC with `fsck.erofs`, `mount -o loop,ro`, `diff -r`, then `X400_PERSIST=0` on the tablet before the real mount.
2. **Direct I/O on both loops** (drops the double page cache): a small aarch64 helper doing `ioctl(fd, LOOP_SET_DIRECT_IO=0x4C08, 1)` after `losetup`; ignore failure. Verify `cat /sys/class/block/loopN/loop/dio` = 1 and `Cached` in /proc/meminfo; A/B the fps; test sparse `persist.img` writes (preallocate 4 GB with `fallocate` if slow).
3. **ext4 of the persistent layer**: `tune2fs -c 0 -i 0 -m 1 persist.img` (One UI up, layer unmounted) removes the forced fsck and the 5 % reserve; mount `-o noatime,commit=30`. Not `nobarrier`, `nojournal`, `data=writeback`, `journal_async_commit` (a cut would punish them). Keep `discard`.
4. OTA layer / chunked push (high benefit for deploys, high effort). 5. Dropping the overlay (<= 2 fps, loses image/data separation: not recommended). 6. Swap/zswap: no change; optional `size=1g` for /tmp (guest_start.sh, now 50 % of RAM).
Bind mounts of directories from /data are out: /data is `nosuid,nodev` (sudo/su would fail) and /usr would be read-only for apt.
Sync: the ext4-in-loop path is safe against a cut (journal commits flush through the loop); `return_to_oneui` already unmounts. Not tested: an abrupt reboot with the layer mounted.
