/* AINF-709 gate: a glibc-linked i686 program (glibc's i386 sockets go through socketcall) must keep working under the
 * games seccomp filter. Exit code = bitmask of failures: 1 socket(AF_UNIX), 2 bind/listen, 4 connect, 8 accept,
 * 16 socketpair(AF_UNIX), 32 socket(AF_INET, SOCK_DGRAM). */
#include <stddef.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>
int main(void) {
  int bad = 0, sv[2];
  struct sockaddr_un a = { .sun_family = AF_UNIX };
  memcpy(a.sun_path, "\0games-glibc32-test", 20);
  socklen_t l = offsetof(struct sockaddr_un, sun_path) + 20;
  int s = socket(AF_UNIX, SOCK_STREAM, 0), c = -1, x = -1;
  if (s < 0) bad |= 1;
  else if (bind(s, (struct sockaddr *)&a, l) || listen(s, 1)) bad |= 2;
  else if ((c = socket(AF_UNIX, SOCK_STREAM, 0)) < 0 || connect(c, (struct sockaddr *)&a, l)) bad |= 4;
  else if ((x = accept(s, NULL, NULL)) < 0) bad |= 8;
  if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv)) bad |= 16;
  int u = socket(AF_INET, SOCK_DGRAM, 0);
  if (u < 0) bad |= 32;
  return bad;
}
