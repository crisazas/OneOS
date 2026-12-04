/* linux-x400: enables LOOP_SET_DIRECT_IO on an attached loop device to avoid double page caching in RAM
 * (f2fs backing file + guest filesystem cache). Best-effort: exits 0 on success, 1 on failure. */
#include <errno.h>
#include <fcntl.h>
#include <linux/loop.h>
#include <stdio.h>
#include <string.h>
#include <sys/ioctl.h>
#include <unistd.h>

#ifndef LOOP_SET_DIRECT_IO
#define LOOP_SET_DIRECT_IO 0x4C08
#endif
#ifndef LOOP_SET_BLOCK_SIZE
#define LOOP_SET_BLOCK_SIZE 0x4C09
#endif

int main(int argc, char **argv)
{
   if (argc < 2) {
      fprintf(stderr, "usage: x400-loopdio /dev/block/loopN [1|0]\n");
      return 2;
   }
   unsigned long val = (argc > 2 && argv[2][0] == '0') ? 0UL : 1UL;
   int fd = open(argv[1], O_RDWR | O_CLOEXEC);
   if (fd < 0)
      fd = open(argv[1], O_RDONLY | O_CLOEXEC);
   if (fd < 0) {
      fprintf(stderr, "x400-loopdio: open %s: %s\n", argv[1], strerror(errno));
      return 1;
   }
   /* f2fs uses 4096-byte blocks: loop logical block size must be 4096 before LOOP_SET_DIRECT_IO succeeds */
   if (val)
      (void)ioctl(fd, LOOP_SET_BLOCK_SIZE, 4096UL);
   int rc = ioctl(fd, LOOP_SET_DIRECT_IO, val);
   int e = errno;
   close(fd);
   if (rc < 0) {
      fprintf(stderr, "x400-loopdio: %s LOOP_SET_DIRECT_IO(%lu): %s\n", argv[1], val, strerror(e));
      return 1;
   }
   return 0;
}
