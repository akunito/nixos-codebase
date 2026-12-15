/* AINF-709 gate: i386 side of the games seccomp filter, raw int 0x80 (no libc). Exit code = bitmask of failures:
 * 1 socketcall(SYS_SOCKET, AF_UNIX) failed (must stay allowed: i386 glibc creates sockets only through it),
 * 2 io_uring_setup not ENOSYS, 4 keyctl not EPERM, 8 unshare(CLONE_NEWUSER|CLONE_NEWNET) not EPERM,
 * 16 userfaultfd not EPERM. The socket-family filter is x86_64-only (see seccomp-gen.c). */
static long sys(long n, long a, long b, long c) {
  long r;
  __asm__ volatile ("int $0x80" : "=a"(r) : "a"(n), "b"(a), "c"(b), "d"(c) : "memory");
  return r;
}
void _start(void) {
  long args[3] = { 1, 1, 0 };
  int bad = 0;
  long sc = sys(102, 1, (long)args, 0);
  if (sc < 0) bad |= 1; else sys(6, sc, 0, 0);
  if (sys(425, 1, 0, 0) != -38) bad |= 2;
  if (sys(288, 0, 0, 0) != -1) bad |= 4;
  if (sys(310, 0x10000000 | 0x40000000, 0, 0) != -1) bad |= 8;
  if (sys(374, 0, 0, 0) != -1) bad |= 16;
  sys(1, bad, 0, 0);
  for (;;) ;
}
