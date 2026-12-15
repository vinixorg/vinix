# Read-only ext4 mounts

Use `mount -t ext4` for a clean Linux ext4 volume. Vinix shares its ext2
block cache, inode I/O and hard-link handling with the ext4 reader. The
mount stays read-only even when requested writable. No journal is replayed.

The mount reads the root directory. Other directories load on first use,
one block at a time. Directory records must fit in the current block and
contain valid names. The reader checks entry types against inode modes
when the filesystem supplies them. Indexed directories are scanned
linearly. The reader supports regular files, directories, inline symlinks
and block-backed symlinks with targets of 1 to 4095 bytes.

Use trusted images. The reader accepts metadata checksums without verifying
them. It checks the extent paths and inode layouts it visits. Unused
subtrees are left untouched.

## Format limits

The reader accepts 1, 2 and 4 KiB blocks, power-of-two inode sizes from
128 bytes through one block, 32-byte group descriptors and 64-byte
descriptors with the `64bit` feature. It supports indirect blocks and
extent trees through depth five. Holes and unwritten extents read as zeros.

The block interface uses 32-bit physical addresses. Unsupported features
include journal recovery, pending orphans, `meta_bg`, MMP, `bigalloc`,
inline file data, encryption, verity, EA inodes, case folding and non-Linux
inode layouts. The reader rejects unsupported inode fields including
high UID/GID bits, high sector counts and extended timestamp epochs.
Timestamps have one-second resolution.

## Host tests

Run the synthetic tests with V. The full suite also uses `mke2fs` to
create ext2 and ext4 images with fragmented files and both forms of
symlink. Set `MKE2FS` to override the path to the image generator.

```sh
v run tests/ext-mount/run-host.v --synthetic
v run tests/ext-mount/run-host.v
```
