/* AINF-709: seccomp filter for the games sandbox, exported as BPF for `bwrap --seccomp`. Default ALLOW (Wine/Proton
 * and pressure-vessel need namespaces, mount, ptrace inside their own pid namespace, modify_ldt, personality, ...);
 * deny what a game never needs and what keeps showing up in kernel LPEs. One filter per arch, merged: x86_64 and i386
 * (32-bit Wine processes). io_uring gets ENOSYS so libraries fall back to plain syscalls; the rest EPERM.
 * socket(): only AF_UNIX, AF_INET, AF_INET6, AF_NETLINK; netlink only ROUTE and KOBJECT_UEVENT; INET/INET6 protocol
 * only 0, ICMP, TCP, UDP, ICMPv6 (SCTP & co. would autoload modules). socketpair(): AF_UNIX only. Compared as MASKED_EQ /
 * GE / NE so garbage in the upper register bits cannot turn an allowed value into a bypass.
 * x86_64 ONLY in effect for the family filter: i386 glibc (2.44 in the store, and the Steam runtime's) creates sockets
 * through socketcall(2) only (a glibc-linked i686 socket() failed with socketcall -> ENOSYS, measured 2026-12-14), and
 * socketcall's arguments sit behind a pointer BPF cannot read, so socketcall stays ALLOWED. The system-wide module
 * block (rare-net-protocols.nix, kernelRareNetProtoBlacklist) covers what this filter cannot see.
 * clone/unshare with CLONE_NEWNET -> EPERM (no fresh network namespace = no CAP_NET_ADMIN over a netns of its own);
 * clone3 -> ENOSYS (flags behind a pointer; glibc falls back to clone). */
#include <errno.h>
#include <fcntl.h>
#include <seccomp.h>
#include <stdio.h>
#include <unistd.h>

static const char *eperm[] = {
  "keyctl", "add_key", "request_key", "userfaultfd", "perf_event_open", "kexec_load", "kexec_file_load",
  "bpf", "syslog", "uselib", "acct", "quotactl", "quotactl_fd", "lookup_dcookie", "nfsservctl", "vm86", "vm86old",
  "init_module", "finit_module", "delete_module", "open_by_handle_at", "name_to_handle_at", "fanotify_init",
  "move_pages", "swapon", "swapoff", "reboot", "settimeofday", "clock_settime", "clock_adjtime", "adjtimex",
  NULL }; /* NOT denied: pivot_root and the new mount API (pressure-vessel nests a bwrap inside) */
static const char *enosys[] = { "io_uring_setup", "io_uring_enter", "io_uring_register", NULL };
enum { AF_MAX_ = 46, NL_MAX_ = 32 };
static const int af_ok[] = { 1 /* UNIX */, 2 /* INET */, 10 /* INET6 */, 16 /* NETLINK */ };
static const int nl_ok[] = { 0 /* ROUTE */, 15 /* KOBJECT_UEVENT */ };

static const int ip_ok[] = { 0, 1 /* ICMP */, 6 /* TCP */, 17 /* UDP */, 58 /* ICMPv6 */ };

static int in(const int *v, int n, int x) { for (int i = 0; i < n; i++) if (v[i] == x) return 1; return 0; }

static int add(scmp_filter_ctx c, uint32_t arch, uint32_t act, const char *name, unsigned cnt, const struct scmp_arg_cmp *a) {
  /* native name resolution + the non-exact add: libseccomp 2.6.2 translates per arch itself (i386 socket is a pseudo
   * number, -101); the _exact variants return EFAULT on an i386-only context (measured 2026-12-14) */
  int nr = seccomp_syscall_resolve_name(name);
  if (nr == __NR_SCMP_ERROR) return 0;
  int r = seccomp_rule_add_array(c, act, nr, cnt, a);
  if (r < 0 && r != -EDOM) { fprintf(stderr, "seccomp-gen: arch %x %s (nr %d, %u args): %d\n", arch, name, nr, cnt, r); return -1; } /* EDOM: not on this arch */
  return 0;
}

static scmp_filter_ctx build(uint32_t arch) {
  scmp_filter_ctx c = seccomp_init(SCMP_ACT_ALLOW);
  if (!c) return NULL;
  if (arch != SCMP_ARCH_X86_64) {
    if (seccomp_arch_add(c, arch) < 0 || seccomp_arch_remove(c, SCMP_ARCH_NATIVE) < 0) return NULL;
  }
  for (const char **s = eperm; *s; s++) if (add(c, arch, SCMP_ACT_ERRNO(EPERM), *s, 0, NULL)) return NULL;
  for (const char **s = enosys; *s; s++) if (add(c, arch, SCMP_ACT_ERRNO(ENOSYS), *s, 0, NULL)) return NULL;
  /* i386: no socket/socketpair rules at all. libseccomp turns argument rules on i386 socket() into rules on the
   * multiplexed socketcall(SYS_SOCKET), which it cannot argument-check, and so refuses EVERY glibc socket (measured
   * 2026-12-14: glibc-linked i686 socket/socketpair/connect all EPERM). The direct i386 socket syscall alone is no
   * barrier while socketcall is open, so the i386 family filter is dropped, not half-kept. */
  if (arch != SCMP_ARCH_X86) {
  for (int d = 0; d < AF_MAX_; d++) {
    if (in(af_ok, 4, d)) continue;
    struct scmp_arg_cmp a[] = { SCMP_A0(SCMP_CMP_MASKED_EQ, 0xffffffff, (scmp_datum_t)d) };
    if (add(c, arch, SCMP_ACT_ERRNO(EPERM), "socket", 1, a)) return NULL;
  }
  struct scmp_arg_cmp big[] = { SCMP_A0(SCMP_CMP_GE, AF_MAX_) };
  if (add(c, arch, SCMP_ACT_ERRNO(EPERM), "socket", 1, big)) return NULL;
  for (int p = 0; p < NL_MAX_; p++) {
    if (in(nl_ok, 2, p)) continue;
    struct scmp_arg_cmp a[] = { SCMP_A0(SCMP_CMP_MASKED_EQ, 0xffffffff, 16), SCMP_A2(SCMP_CMP_MASKED_EQ, 0xffffffff, (scmp_datum_t)p) };
    if (add(c, arch, SCMP_ACT_ERRNO(EPERM), "socket", 2, a)) return NULL;
  }
  struct scmp_arg_cmp nlbig[] = { SCMP_A0(SCMP_CMP_MASKED_EQ, 0xffffffff, 16), SCMP_A2(SCMP_CMP_GE, NL_MAX_) };
  if (add(c, arch, SCMP_ACT_ERRNO(EPERM), "socket", 2, nlbig)) return NULL;
  /* INET/INET6 protocol: deny [0,64) minus ip_ok as aligned blocks (MASKED_EQ), and everything >= 64 */
  static const int fam[] = { 2, 10 };
  for (int f = 0; f < 2; f++) {
    for (int v = 0; v < 64;) {
      if (in(ip_ok, 5, v)) { v++; continue; }
      int size = 1;
      for (;;) {
        int n = size * 2, ok = (v % n == 0) && (v + n <= 64);
        for (int i = v; ok && i < v + n; i++) if (in(ip_ok, 5, i)) ok = 0;
        if (!ok) break;
        size = n;
      }
      struct scmp_arg_cmp a[] = { SCMP_A0(SCMP_CMP_MASKED_EQ, 0xffffffff, (scmp_datum_t)fam[f]),
                                  SCMP_A2(SCMP_CMP_MASKED_EQ, 0xffffffff & ~(scmp_datum_t)(size - 1), (scmp_datum_t)v) };
      if (add(c, arch, SCMP_ACT_ERRNO(EPERM), "socket", 2, a)) return NULL;
      v += size;
    }
    struct scmp_arg_cmp a[] = { SCMP_A0(SCMP_CMP_MASKED_EQ, 0xffffffff, (scmp_datum_t)fam[f]), SCMP_A2(SCMP_CMP_GE, 64) };
    if (add(c, arch, SCMP_ACT_ERRNO(EPERM), "socket", 2, a)) return NULL;
  }
  struct scmp_arg_cmp sp[] = { SCMP_A0(SCMP_CMP_NE, 1) };
  if (add(c, arch, SCMP_ACT_ERRNO(EPERM), "socketpair", 1, sp)) return NULL;
  }
  struct scmp_arg_cmp nn[] = { SCMP_A0(SCMP_CMP_MASKED_EQ, 0x40000000 /* CLONE_NEWNET */, 0x40000000) };
  if (add(c, arch, SCMP_ACT_ERRNO(EPERM), "clone", 1, nn) || add(c, arch, SCMP_ACT_ERRNO(EPERM), "unshare", 1, nn)) return NULL;
  if (add(c, arch, SCMP_ACT_ERRNO(ENOSYS), "clone3", 0, NULL)) return NULL;
  return c;
}

int main(int argc, char **argv) {
  if (argc != 2) return 2;
  scmp_filter_ctx c64 = build(SCMP_ARCH_X86_64), c32 = build(SCMP_ARCH_X86);
  if (!c64 || !c32 || seccomp_merge(c64, c32) < 0) return 1;
  int fd = open(argv[1], O_WRONLY | O_CREAT | O_TRUNC, 0644);
  if (fd < 0 || seccomp_export_bpf(c64, fd) < 0) return 1;
  close(fd);
  seccomp_release(c64);
  return 0;
}
