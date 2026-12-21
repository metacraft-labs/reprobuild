/*
 * net_confine_linux.c -- run-time enforcement of `netDenied` on Linux.
 *
 * Sandbox-And-Monitoring.md, section "Run-time enforcement of `netDenied` on
 * Linux (SRE-M1)". The engine starts an enforced action through its monitor
 * process (`repro internal io monitor --net-denied-report=<file>`). Before the
 * monitor does anything else it calls repro_net_confine_enter(), which forks:
 *
 *   PARENT  the SUPERVISOR. It stays in the host's namespaces, takes the
 *           child's seccomp listener (pidfd_getfd(2)), answers every routed
 *           socket call, writes the report, and when the child exits it exits
 *           with the child's status. It never returns from
 *           repro_net_confine_enter().
 *   CHILD   enters a new user namespace (its uid and gid mapped to
 *           themselves), a new network namespace whose loopback it brings up,
 *           and a new mount namespace with private propagation; covers every
 *           pathname socket the host has bound with /dev/null; marks inherited
 *           sockets close-on-exec; installs the seccomp filter; and RETURNS 0,
 *           to run the monitor. Everything the action runs descends from it.
 *
 * Condition 1 of the spec (every route closed): the network namespace has no
 * route but its own loopback, and scopes abstract unix sockets; the cover
 * makes every pathname socket the host had bound at start a non-socket in the
 * action's view, except the exempt ones (the blessed harness endpoint and the
 * RunQuota endpoint, neither of which talks to the network for the action); a
 * connect to the name-service daemon's socket is answered ECONNREFUSED,
 * unreported, whatever the host has bound there (decide_unix); inherited
 * sockets do not cross the action's execve; and
 * io_uring_setup fails with ENOSYS because io_uring's operations do not pass
 * through seccomp.
 *
 * Condition 2 (every refused attempt reported): connect, sendto with an
 * address, sendmsg and sendmmsg (and the 32-bit / x32 socket calls) reach the
 * supervisor, which writes one report line BEFORE it answers a refused call.
 *
 * An allowed call CONTINUEs (SECCOMP_USER_NOTIF_FLAG_CONTINUE). Another thread
 * can change the address between the check and the kernel's use of it (the
 * documented seccomp_unotify TOCTOU); what such a swap can reach is what the
 * namespaces and the cover leave -- the action's own sockets and a pathname
 * socket the host created after the action started. The spec records this as
 * an accepted limit, as the threat model's G2 does for execution leases.
 *
 * When the mechanism cannot be set up (no unprivileged user namespaces, no
 * seccomp user notification, no pidfd_getfd, an unsupported architecture),
 * repro_net_confine_enter() returns 1 in the ORIGINAL process, which runs the
 * monitor unconfined, after writing `unenforced\t<cause>` to the report. The
 * engine then keeps the action's result out of the cache.
 *
 * Report format (one line per record, fields separated by TAB; this is a
 * transient hand-over to the engine, read once, never a source of truth):
 *
 *   reprobuild-net-denied v1
 *   enforced\thidden=<n>\tcover-failed=<n>
 *   refused\t<call>\t<destination>\t<pid>\t<exe>\t<object>\x1f<object>...
 *   reached\t<url>
 *   reached-suppressed\t<n>
 *   suppressed\t<n>
 *   end
 * or
 *   reprobuild-net-denied v1
 *   unenforced\t<cause>
 *
 * A `netFetch` action (Sandbox-And-Monitoring.md, "Run-time `netFetch`
 * destinations as evidence (SRE-M2)") is confined the same way, and given
 * its tracked destinations: the child also binds the egress proxy's listener
 * on 127.0.0.1:NEP_PORT in its new network namespace, and the supervisor
 * serves it (net_egress_proxy_linux.c). A request the proxy grants is a
 * `reached` line; one it refuses is a `refused` line with call `proxy`, pid
 * 0, and the refused request as its destination.
 *
 * References: seccomp_unotify(2), https://man7.org/linux/man-pages/man2/seccomp_unotify.2.html;
 * pidfd_getfd(2); user_namespaces(7); sock_diag(7) and unix_diag (UDIAG_SHOW_VFS).
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <linux/rtnetlink.h>
#include <linux/audit.h>
#include <linux/filter.h>
#include <linux/netlink.h>
#include <linux/seccomp.h>
#include <linux/sock_diag.h>
#include <linux/unix_diag.h>
#include <net/if.h>
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mount.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/sysmacros.h>
#include <sys/types.h>
#include <sys/uio.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

#include "net_egress_proxy_linux.h"

#ifndef SECCOMP_FILTER_FLAG_NEW_LISTENER
#define SECCOMP_FILTER_FLAG_NEW_LISTENER (1UL << 3)
#endif
#ifndef SECCOMP_RET_USER_NOTIF
#define SECCOMP_RET_USER_NOTIF 0x7fc00000U
#endif
#ifndef SECCOMP_USER_NOTIF_FLAG_CONTINUE
#define SECCOMP_USER_NOTIF_FLAG_CONTINUE (1UL << 0)
#endif
#ifndef SYS_pidfd_open
#define SYS_pidfd_open 434
#endif
#ifndef SYS_pidfd_getfd
#define SYS_pidfd_getfd 438
#endif
#ifndef SYS_openat2
#define SYS_openat2 437
#endif

/* The architecture the filter is built for, and its compat ABI. */
#if defined(__x86_64__)
#define NC_NATIVE_ARCH AUDIT_ARCH_X86_64
#define NC_COMPAT_ARCH AUDIT_ARCH_I386
#define NC_HAVE_X32 1
#define NC_X32_BIT 0x40000000U
/* i386 numbers (arch/x86/entry/syscalls/syscall_32.tbl). */
static const unsigned nc_compat_socket_nrs[] = {102 /* socketcall */, 362 /* connect */,
  369 /* sendto */, 370 /* sendmsg */, 345 /* sendmmsg */};
#define NC_COMPAT_IO_URING_SETUP 425U
/* x32 numbers, without the x32 bit (syscall_64.tbl, "x32" rows included). */
static const unsigned nc_x32_socket_nrs[] = {42 /* connect */, 44 /* sendto */,
  518 /* sendmsg */, 538 /* sendmmsg */, 46, 307};
#elif defined(__aarch64__)
#define NC_NATIVE_ARCH AUDIT_ARCH_AARCH64
#define NC_COMPAT_ARCH AUDIT_ARCH_ARM
#define NC_HAVE_X32 0
/* arm EABI numbers (arch/arm/tools/syscall.tbl). */
static const unsigned nc_compat_socket_nrs[] = {102 /* socketcall */, 283 /* connect */,
  290 /* sendto */, 296 /* sendmsg */, 374 /* sendmmsg */};
#define NC_COMPAT_IO_URING_SETUP 425U
#endif

#if defined(NC_NATIVE_ARCH)
#define NC_SUPPORTED 1
#else
#define NC_SUPPORTED 0
#define NC_NATIVE_ARCH 0U
#define NC_HAVE_X32 0
#endif
#ifndef SYS_io_uring_setup
#define SYS_io_uring_setup 425
#endif

#define NC_MAX_REFUSAL_LINES 256
#define NC_MAX_REACHED_LINES 4096
#define NC_MAX_OBJECTS 64

/* ------------------------------------------------------------------------ */
/* Small helpers.                                                           */
/* ------------------------------------------------------------------------ */

static int write_all(int fd, const char *buf, size_t len) {
  while (len > 0) {
    ssize_t n = write(fd, buf, len);
    if (n < 0) {
      if (errno == EINTR) continue;
      return -1;
    }
    buf += n; len -= (size_t)n;
  }
  return 0;
}

/* A report field: TAB, newline and the object separator would break the line
   format, so each becomes '?'. */
static void field_copy(char *out, size_t cap, const char *in) {
  size_t i = 0;
  for (; in && in[i] && i + 1 < cap; i++) {
    char c = in[i];
    out[i] = (c == '\t' || c == '\n' || c == '\r' || c == '\x1f') ? '?' : c;
  }
  out[i < cap ? i : cap - 1] = 0;
}

static int write_map_file(const char *name, const char *text) {
  char path[64];
  snprintf(path, sizeof path, "/proc/self/%s", name);
  int fd = open(path, O_WRONLY | O_CLOEXEC);
  if (fd < 0) return -1;
  int rc = write_all(fd, text, strlen(text));
  close(fd);
  return rc;
}

/* ------------------------------------------------------------------------ */
/* The supervisor's state.                                                  */
/* ------------------------------------------------------------------------ */

static int nc_report_fd = -1;
static int nc_report_failed = 0;
static unsigned long nc_refusal_lines = 0;
static unsigned long nc_suppressed = 0;
static volatile pid_t nc_child = 0;
static int nc_diag_fd = -1;          /* NETLINK_SOCK_DIAG, in the child's netns */
static int nc_host_diag_fd = -1;     /* NETLINK_SOCK_DIAG, in the host's netns */
/* The exempt sockets (dev, ino): the blessed harness endpoint and the
   RunQuota endpoint. Neither talks to the network on the action's behalf. */
#define NC_MAX_EXEMPT 8
static dev_t nc_exempt_dev[NC_MAX_EXEMPT];
static ino_t nc_exempt_ino[NC_MAX_EXEMPT];
static int nc_n_exempt = 0;

static int is_exempt(const struct stat *st) {
  for (int i = 0; i < nc_n_exempt; i++)
    if (st->st_dev == nc_exempt_dev[i] && st->st_ino == nc_exempt_ino[i]) return 1;
  return 0;
}

/* The egress proxy's threads write report lines too, so every line and the
   counters are taken under one lock. */
static pthread_mutex_t nc_report_lock = PTHREAD_MUTEX_INITIALIZER;
static unsigned long nc_reached_lines = 0;
static unsigned long nc_reached_suppressed = 0;
/* The reached URLs already reported (64-bit FNV-1a), so each appears once:
   a step that fetches one URL many times does not push others out. */
static uint64_t nc_reached_seen[NC_MAX_REACHED_LINES];
static int nc_proxy_started = 0;

static void report_line(const char *line) {
  pthread_mutex_lock(&nc_report_lock);
  if (nc_report_fd < 0 || nc_report_failed) nc_report_failed = 1;
  else if (write_all(nc_report_fd, line, strlen(line)) != 0) nc_report_failed = 1;
  pthread_mutex_unlock(&nc_report_lock);
}

/* The process's executable and the code objects it has mapped executable,
   for the report. */
static void describe_process(pid_t pid, char *exe, size_t exe_cap,
                             char *objects, size_t obj_cap) {
  char link[64], buf[PATH_MAX];
  snprintf(link, sizeof link, "/proc/%d/exe", (int)pid);
  ssize_t n = readlink(link, buf, sizeof buf - 1);
  if (n < 0) n = 0;
  buf[n] = 0;
  field_copy(exe, exe_cap, n > 0 ? buf : "?");
  objects[0] = 0;
  char maps[64];
  snprintf(maps, sizeof maps, "/proc/%d/maps", (int)pid);
  FILE *f = fopen(maps, "re");
  if (!f) return;
  char line[PATH_MAX + 256];
  char seen[NC_MAX_OBJECTS][256];
  int nseen = 0;
  size_t used = 0;
  while (fgets(line, sizeof line, f) && nseen < NC_MAX_OBJECTS) {
    /* address perms offset dev inode path */
    char perms[8] = "";
    if (sscanf(line, "%*s %7s", perms) != 1 || perms[2] != 'x') continue;
    char *path = strchr(line, '/');
    if (!path) continue;
    size_t l = strcspn(path, "\n");
    path[l] = 0;
    int dup = 0;
    for (int i = 0; i < nseen; i++)
      if (!strncmp(seen[i], path, sizeof seen[i] - 1)) { dup = 1; break; }
    if (dup) continue;
    snprintf(seen[nseen++], sizeof seen[0], "%s", path);
    char clean[PATH_MAX];
    field_copy(clean, sizeof clean, path);
    size_t cl = strlen(clean);
    if (used + cl + 2 >= obj_cap) break;
    if (used > 0) objects[used++] = '\x1f';
    memcpy(objects + used, clean, cl);
    used += cl;
    objects[used] = 0;
  }
  fclose(f);
}

static void report_refusal(const char *call, const char *dest, pid_t pid) {
  pthread_mutex_lock(&nc_report_lock);
  int over = nc_refusal_lines >= NC_MAX_REFUSAL_LINES;
  if (over) nc_suppressed++; else nc_refusal_lines++;
  pthread_mutex_unlock(&nc_report_lock);
  if (over) return;
  char exe[PATH_MAX], objects[8192], d[512], line[PATH_MAX + 8192 + 768];
  exe[0] = 0;
  objects[0] = 0;
  if (pid > 0) describe_process(pid, exe, sizeof exe, objects, sizeof objects);
  field_copy(d, sizeof d, dest);
  snprintf(line, sizeof line, "refused\t%s\t%s\t%d\t%s\t%s\n", call, d, (int)pid,
           exe, objects);
  report_line(line);
}

/* The egress proxy's decisions (net_egress_proxy_linux.c): a granted
   request is a `reached` line; a refused one is a refusal by `proxy`, which
   fails the action. Called on the proxy's threads, before the client is
   answered. */
static void report_proxy_decision(int reached, const char *what) {
  if (!reached) {
    report_refusal("proxy", what, 0);
    return;
  }
  uint64_t h = 1469598103934665603ULL;
  for (const char *c = what; *c; c++) { h ^= (unsigned char)*c; h *= 1099511628211ULL; }
  pthread_mutex_lock(&nc_report_lock);
  int seen = 0;
  for (unsigned long i = 0; i < nc_reached_lines; i++)
    if (nc_reached_seen[i] == h) { seen = 1; break; }
  int over = !seen && nc_reached_lines >= NC_MAX_REACHED_LINES;
  if (over) nc_reached_suppressed++;
  else if (!seen) nc_reached_seen[nc_reached_lines++] = h;
  pthread_mutex_unlock(&nc_report_lock);
  if (seen || over) return;
  char u[4352], line[4400];
  field_copy(u, sizeof u, what);
  snprintf(line, sizeof line, "reached\t%s\n", u);
  report_line(line);
}

/* ------------------------------------------------------------------------ */
/* Reading the child's memory.                                              */
/* ------------------------------------------------------------------------ */

static ssize_t read_mem(pid_t pid, uint64_t addr, void *buf, size_t len) {
  struct iovec local = { buf, len };
  struct iovec remote = { (void *)(uintptr_t)addr, len };
  ssize_t n = process_vm_readv(pid, &local, 1, &remote, 1, 0);
  if (n >= 0) return n;
  char path[64];
  snprintf(path, sizeof path, "/proc/%d/mem", (int)pid);
  int fd = open(path, O_RDONLY | O_CLOEXEC);
  if (fd < 0) return -1;
  n = pread(fd, buf, len, (off_t)addr);
  close(fd);
  return n;
}

/* ------------------------------------------------------------------------ */
/* Deciding a destination.                                                  */
/* ------------------------------------------------------------------------ */

enum verdict { V_ALLOW, V_ANSWER, V_REFUSE };

struct decision {
  enum verdict v;
  int err;              /* the errno answered for V_ANSWER and V_REFUSE */
  char dest[512];       /* the destination, for a report */
};

/* Whether a socket of the child's network namespace listens (TCP) or is bound
   (UDP) on `port`, read from /proc/<pid>/net, which shows the namespace of
   that task. In the action's namespace every such socket is the action's. */
static int own_ip_port(pid_t pid, unsigned port) {
  static const char *tables[] = {"tcp", "tcp6", "udp", "udp6"};
  for (int t = 0; t < 4; t++) {
    char path[64];
    snprintf(path, sizeof path, "/proc/%d/net/%s", (int)pid, tables[t]);
    FILE *f = fopen(path, "re");
    if (!f) continue;
    char line[512];
    if (!fgets(line, sizeof line, f)) { fclose(f); continue; }   /* header */
    while (fgets(line, sizeof line, f)) {
      char local[128] = "", remote[128] = "";
      unsigned st = 0;
      if (sscanf(line, "%*s %127s %127s %x", local, remote, &st) != 3) continue;
      char *colon = strrchr(local, ':');
      if (!colon) continue;
      unsigned p = (unsigned)strtoul(colon + 1, NULL, 16);
      if (p != port) continue;
      int tcp = t < 2;
      if ((tcp && st == 0x0A) || !tcp) { fclose(f); return 1; }
    }
    fclose(f);
  }
  return 0;
}

static int is_loopback_or_any(const struct sockaddr *sa) {
  if (sa->sa_family == AF_INET) {
    uint32_t a = ntohl(((const struct sockaddr_in *)sa)->sin_addr.s_addr);
    return (a >> 24) == 127 || a == 0;
  }
  const struct in6_addr *a6 = &((const struct sockaddr_in6 *)sa)->sin6_addr;
  if (IN6_IS_ADDR_LOOPBACK(a6) || IN6_IS_ADDR_UNSPECIFIED(a6)) return 1;
  if (IN6_IS_ADDR_V4MAPPED(a6)) {
    uint32_t a = ntohl(((const uint32_t *)a6->s6_addr)[3]);
    return (a >> 24) == 127 || a == 0;
  }
  return 0;
}

/* io-mon's spelling of an IP peer: a.b.c.d:port, [v6]:port. */
static void format_ip(const struct sockaddr *sa, char *out, size_t cap) {
  char host[INET6_ADDRSTRLEN] = "?";
  if (sa->sa_family == AF_INET) {
    const struct sockaddr_in *in = (const struct sockaddr_in *)sa;
    inet_ntop(AF_INET, &in->sin_addr, host, sizeof host);
    snprintf(out, cap, "%s:%u", host, (unsigned)ntohs(in->sin_port));
  } else {
    const struct sockaddr_in6 *in6 = (const struct sockaddr_in6 *)sa;
    inet_ntop(AF_INET6, &in6->sin6_addr, host, sizeof host);
    snprintf(out, cap, "[%s]:%u", host, (unsigned)ntohs(in6->sin6_port));
  }
}

/* The device number as UNIX_DIAG_VFS reports it: the superblock's kernel
   dev_t (`uv.udiag_vfs_dev = dentry->d_sb->s_dev`, net/unix/diag.c), whose
   encoding is the kernel's MKDEV, `major << 20 | minor`
   (include/linux/kdev_t.h) -- NOT the userspace encoding stat(2) returns.
   The two agree only for major 0 and a minor below 256, so a socket on a
   block-device filesystem, or on a tmpfs whose minor is 256 or more, would
   otherwise not be recognised as the action's own. */
static uint32_t diag_dev(dev_t d) {
  return ((uint32_t)major(d) << 20) | (uint32_t)minor(d);
}

/* Whether a unix socket bound in the network namespace of the
   NETLINK_SOCK_DIAG socket `diag_fd` has the VFS identity (dev, ino): a
   sock_diag dump over that socket. A dump lists the sockets of the
   namespace the diag socket was created in, whatever process asks.
   Returns 1 bound there, 0 not, -1 unknown. */
static int unix_socket_bound_in(int diag_fd, dev_t dev, ino_t ino) {
  if (diag_fd < 0) return -1;
  struct {
    struct nlmsghdr nlh;
    struct unix_diag_req req;
  } msg;
  memset(&msg, 0, sizeof msg);
  msg.nlh.nlmsg_len = sizeof msg;
  msg.nlh.nlmsg_type = SOCK_DIAG_BY_FAMILY;
  msg.nlh.nlmsg_flags = NLM_F_REQUEST | NLM_F_DUMP;
  msg.nlh.nlmsg_seq = 1;
  msg.req.sdiag_family = AF_UNIX;
  msg.req.udiag_states = ~0U;
  msg.req.udiag_show = UDIAG_SHOW_VFS;
  struct sockaddr_nl nl = { .nl_family = AF_NETLINK };
  if (sendto(diag_fd, &msg, sizeof msg, 0, (struct sockaddr *)&nl, sizeof nl) < 0)
    return -1;
  uint32_t want_dev = diag_dev(dev), want_ino = (uint32_t)ino;
  int found = 0;
  char buf[16384];
  for (;;) {
    ssize_t n = recv(diag_fd, buf, sizeof buf, 0);
    if (n < 0) { if (errno == EINTR) continue; return -1; }
    for (struct nlmsghdr *h = (struct nlmsghdr *)buf; NLMSG_OK(h, (size_t)n);
         h = NLMSG_NEXT(h, n)) {
      if (h->nlmsg_type == NLMSG_DONE) return found;
      if (h->nlmsg_type == NLMSG_ERROR) return found ? 1 : -1;
      struct unix_diag_msg *um = NLMSG_DATA(h);
      int len = (int)h->nlmsg_len - NLMSG_LENGTH(sizeof *um);
      struct rtattr *a = (struct rtattr *)(um + 1);
      for (; RTA_OK(a, len); a = RTA_NEXT(a, len)) {
        if (a->rta_type != UNIX_DIAG_VFS) continue;
        struct unix_diag_vfs *v = RTA_DATA(a);
        if (v->udiag_vfs_ino == want_ino && v->udiag_vfs_dev == want_dev) found = 1;
      }
    }
  }
}

struct nc_open_how { uint64_t flags; uint64_t mode; uint64_t resolve; };
#define NC_RESOLVE_IN_ROOT 0x10
/* How often decide_unix retries an openat2 that answered EAGAIN. Each try is
   independent of the last race, so a bound this size is never reached in
   practice; reaching it refuses, as any unresolvable destination does. */
#define NC_OPENAT2_EAGAIN_TRIES 1024

/* The names under which a C library's NSS client reaches the host's
   name-service cache daemon (nscd, or a replacement such as nsncd): glibc's
   and musl's _PATH_NSCDSOCKET, and the /run spelling a distribution that
   moved /var/run uses. A user, group or host lookup connects here first and
   reads the files when the connect fails. */
static const char *const nc_name_service_sockets[] = {
  "/var/run/nscd/socket", "/run/nscd/socket",
};

static int is_name_service_socket(const char *name) {
  for (size_t i = 0; i < sizeof nc_name_service_sockets / sizeof nc_name_service_sockets[0]; i++)
    if (strcmp(name, nc_name_service_sockets[i]) == 0) return 1;
  return 0;
}

/* Decides a unix destination. A pathname is resolved the way the kernel
   resolves it for the child: an absolute one inside the child's root, a
   relative one from its cwd. */
static void decide_unix(pid_t pid, const struct sockaddr_un *un, socklen_t len,
                        struct decision *d) {
  size_t off = offsetof(struct sockaddr_un, sun_path);
  if (len <= (socklen_t)off) { d->v = V_ALLOW; return; }        /* unnamed */
  size_t n = (size_t)len - off;
  if (n > sizeof un->sun_path) n = sizeof un->sun_path;
  if (un->sun_path[0] == 0) { d->v = V_ALLOW; return; }         /* abstract */
  char name[sizeof un->sun_path + 1];
  size_t l = strnlen(un->sun_path, n);
  memcpy(name, un->sun_path, l); name[l] = 0;
  snprintf(d->dest, sizeof d->dest, "unix:%s", name);
  /* The name-service daemon: denied, never reached and never reported, by
     name and before any lookup, so the answer is the same on every host and
     every run. A Nix bash looks its user up at start-up, so every confined
     step makes these connects. The cover alone did not decide them: nscd
     binds a new socket each time it restarts (some hosts restart it many
     times a day), and a step that runs across a restart, or starts while
     the socket is missing, sees a host socket no cover hides, which was
     refused and reported and failed a step that exited 0. The lookup
     falls back to the files, so the step still resolves its user; a hosts
     lookup reaches no daemon, so nscd is no route out. */
  if (is_name_service_socket(name)) { d->v = V_ANSWER; d->err = ECONNREFUSED; return; }
  int absolute = name[0] == '/';
  char base[64];
  snprintf(base, sizeof base, "/proc/%d/%s", (int)pid, absolute ? "root" : "cwd");
  int dirfd = open(base, O_PATH | O_DIRECTORY | O_CLOEXEC);
  if (dirfd < 0) { d->v = V_REFUSE; d->err = ECONNREFUSED; return; }
  int fd;
  if (absolute) {
    struct nc_open_how how = { .flags = O_PATH | O_CLOEXEC, .mode = 0,
                               .resolve = NC_RESOLVE_IN_ROOT };
    /* RESOLVE_IN_ROOT answers EAGAIN when a rename or mount anywhere on the
       host races a ".." step, because the kernel cannot then prove the walk
       stayed inside the root; openat2(2) lets the caller retry. NixOS reaches nscd's socket through /var/run -> ../run, so on a
       busy host about one resolution in 1,400 answered EAGAIN, which fell
       through to a refusal and failed the build (measured 2026-12-12:
       1,457 of 2,000,000 through var/run, 0 of 2,000,000 through run).
       Retry, bounded (NC_OPENAT2_EAGAIN_TRIES). */
    int tries = 0;
    do {
      fd = (int)syscall(SYS_openat2, dirfd, name[1] ? name + 1 : ".", &how, sizeof how);
    } while (fd < 0 && errno == EAGAIN && ++tries < NC_OPENAT2_EAGAIN_TRIES);
    if (fd < 0 && errno == ENOSYS) {
      char view[PATH_MAX + 64];
      snprintf(view, sizeof view, "%s%s", base, name);
      fd = open(view, O_PATH | O_CLOEXEC);
    }
  } else {
    fd = openat(dirfd, name, O_PATH | O_CLOEXEC);
  }
  int e = errno;
  close(dirfd);
  if (fd < 0) {
    /* The name reaches nothing in the child's view: answer what the kernel
       would, unreported (Distributed-Execution-Threat-Model G38). */
    if (e == ENOENT || e == ENOTDIR || e == EACCES || e == ELOOP ||
        e == ENAMETOOLONG) {
      d->v = V_ANSWER; d->err = e; return;
    }
    /* Unresolvable for another reason (EAGAIN that outlasted the retries
       included): refused, but saying why, so the report does not read
       as a reachable host socket. */
    size_t used = strnlen(d->dest, sizeof d->dest);
    snprintf(d->dest + used, sizeof d->dest - used, " (unresolved: %s)",
             strerror(e));
    d->v = V_REFUSE; d->err = ECONNREFUSED; return;
  }
  struct stat st;
  int ok = fstat(fd, &st) == 0;
  close(fd);
  if (!ok) { d->v = V_REFUSE; d->err = ECONNREFUSED; return; }
  if (!S_ISSOCK(st.st_mode)) { d->v = V_ANSWER; d->err = ECONNREFUSED; return; }
  if (is_exempt(&st)) { d->v = V_ALLOW; return; }
  /* Bound in the action's namespace: every socket there is the action's. */
  int own = unix_socket_bound_in(nc_diag_fd, st.st_dev, st.st_ino);
  if (own == 1) { d->v = V_ALLOW; return; }
  /* A socket file that no socket of the action's or the host's namespace
     binds: a stale endpoint, typically the action's own whose listener has
     exited (a daemon probing for a predecessor, a client waiting for a
     listener, a probe given a dead endpoint). A connect reaches nothing and
     the kernel answers ECONNREFUSED, so the supervisor answers that itself,
     unreported, as it does a name that is not a socket (G38). The call never
     runs, so a socket bound between this check and the answer is not
     reached either. Unknown (a failed dump) on either side refuses and
     reports, as before. */
  if (own == 0 && unix_socket_bound_in(nc_host_diag_fd, st.st_dev, st.st_ino) == 0) {
    d->v = V_ANSWER; d->err = ECONNREFUSED; return;
  }
  d->v = V_REFUSE; d->err = ECONNREFUSED;
}

static void decide_dest(pid_t pid, uint64_t addr, socklen_t len, struct decision *d) {
  memset(d, 0, sizeof *d);
  if (addr == 0) { d->v = V_ALLOW; return; }    /* no address: a connected socket */
  struct sockaddr_storage ss;
  memset(&ss, 0, sizeof ss);
  if (len > sizeof ss) len = sizeof ss;
  if (len < sizeof(sa_family_t)) { d->v = V_ANSWER; d->err = EINVAL; return; }
  if (read_mem(pid, addr, &ss, len) != (ssize_t)len) {
    snprintf(d->dest, sizeof d->dest, "unreadable address");
    d->v = V_REFUSE; d->err = EFAULT; return;
  }
  struct sockaddr *sa = (struct sockaddr *)&ss;
  switch (sa->sa_family) {
  case AF_UNSPEC:
  case AF_NETLINK:
    d->v = V_ALLOW; return;
  case AF_UNIX:
    decide_unix(pid, (struct sockaddr_un *)&ss, len, d); return;
  case AF_INET:
  case AF_INET6: {
    if ((sa->sa_family == AF_INET && len < sizeof(struct sockaddr_in)) ||
        (sa->sa_family == AF_INET6 && len < sizeof(struct sockaddr_in6))) {
      d->v = V_ANSWER; d->err = EINVAL; return;
    }
    format_ip(sa, d->dest, sizeof d->dest);
    unsigned port = ntohs(sa->sa_family == AF_INET
                            ? ((struct sockaddr_in *)sa)->sin_port
                            : ((struct sockaddr_in6 *)sa)->sin6_port);
    int loop = is_loopback_or_any(sa);
    if (loop && own_ip_port(pid, port)) { d->v = V_ALLOW; return; }
    d->v = V_REFUSE; d->err = loop ? ECONNREFUSED : ENETUNREACH; return;
  }
  default:
    snprintf(d->dest, sizeof d->dest, "family=%d", (int)sa->sa_family);
    d->v = V_REFUSE; d->err = EAFNOSUPPORT; return;
  }
}

/* ------------------------------------------------------------------------ */
/* Answering a notification.                                                */
/* ------------------------------------------------------------------------ */

static int is_native_nr(unsigned nr, long want) { return want >= 0 && nr == (unsigned)want; }

static void handle_notification(int nfd) {
  struct seccomp_notif req;
  struct seccomp_notif_resp resp;
  memset(&req, 0, sizeof req);
  if (ioctl(nfd, SECCOMP_IOCTL_NOTIF_RECV, &req) != 0) return;
  memset(&resp, 0, sizeof resp);
  resp.id = req.id;
  pid_t pid = (pid_t)req.pid;
  const __u64 *a = req.data.args;
  unsigned nr = (unsigned)req.data.nr;
  struct decision d;
  memset(&d, 0, sizeof d);
  const char *call = "connect";
  int native = req.data.arch == NC_NATIVE_ARCH;
#if NC_HAVE_X32
  if (native && (nr & NC_X32_BIT)) native = 0;
#endif
  if (!native) {
    /* A 32-bit or x32 socket call: refused, unread. Its argument layout is
       another ABI's, and the call is not needed by any measured build. */
    char what[64];
    snprintf(what, sizeof what, "compat-syscall=%u", nr);
    snprintf(d.dest, sizeof d.dest, "%s", what);
    d.v = V_REFUSE; d.err = EPERM; call = "compat";
  } else if (is_native_nr(nr, SYS_connect)) {
    decide_dest(pid, a[1], (socklen_t)a[2], &d);
  } else if (is_native_nr(nr, SYS_sendto)) {
    call = "sendto";
    decide_dest(pid, a[4], (socklen_t)a[5], &d);
  } else if (is_native_nr(nr, SYS_sendmsg)) {
    call = "sendmsg";
    struct msghdr mh;
    if (read_mem(pid, a[1], &mh, sizeof mh) != (ssize_t)sizeof mh) {
      snprintf(d.dest, sizeof d.dest, "unreadable message header");
      d.v = V_REFUSE; d.err = EFAULT;
    } else {
      decide_dest(pid, (uint64_t)(uintptr_t)mh.msg_name, mh.msg_namelen, &d);
    }
  } else if (is_native_nr(nr, SYS_sendmmsg)) {
    call = "sendmmsg";
    unsigned vlen = (unsigned)a[2];
    if (vlen > 1024) vlen = 1024;              /* the kernel's UIO_MAXIOV cap */
    d.v = V_ALLOW;
    for (unsigned i = 0; i < vlen && d.v == V_ALLOW; i++) {
      struct mmsghdr mm;
      if (read_mem(pid, a[1] + (uint64_t)i * sizeof mm, &mm, sizeof mm) != (ssize_t)sizeof mm) {
        snprintf(d.dest, sizeof d.dest, "unreadable message header");
        d.v = V_REFUSE; d.err = EFAULT;
        break;
      }
      decide_dest(pid, (uint64_t)(uintptr_t)mm.msg_hdr.msg_name,
                  mm.msg_hdr.msg_namelen, &d);
    }
  } else {
    /* Nothing else is routed here; refuse rather than continue unexamined. */
    snprintf(d.dest, sizeof d.dest, "syscall=%u", nr);
    d.v = V_REFUSE; d.err = EPERM; call = "unexpected";
  }
  /* The child may have died, or the call been interrupted, while it was
     examined; a stale id is answered by nobody. */
  if (ioctl(nfd, SECCOMP_IOCTL_NOTIF_ID_VALID, &req.id) != 0) return;
  switch (d.v) {
  case V_ALLOW:
    resp.flags = SECCOMP_USER_NOTIF_FLAG_CONTINUE;
    break;
  case V_ANSWER:
    resp.error = -d.err;
    break;
  case V_REFUSE:
    report_refusal(call, d.dest, pid);
    resp.error = -d.err;
    break;
  }
  ioctl(nfd, SECCOMP_IOCTL_NOTIF_SEND, &resp);
}

/* ------------------------------------------------------------------------ */
/* The filter.                                                              */
/* ------------------------------------------------------------------------ */

#define NC_MAX_PROG 128
struct prog { struct sock_filter f[NC_MAX_PROG]; int n; int overflow; };
static void emit(struct prog *p, struct sock_filter s) {
  if (p->n >= NC_MAX_PROG) { p->overflow = 1; return; }
  p->f[p->n++] = s;
}
#define STMT(c, k) emit(p, (struct sock_filter)BPF_STMT((c), (k)))
#define JUMP(c, k, jt, jf) emit(p, (struct sock_filter)BPF_JUMP((c), (k), (jt), (jf)))
#define ARG_LO(i) (offsetof(struct seccomp_data, args) + 8 * (i))
#define ARG_HI(i) (offsetof(struct seccomp_data, args) + 8 * (i) + 4)

#if NC_SUPPORTED
static int build_and_install_filter(void) {
  struct prog prog_storage;
  struct prog *p = &prog_storage;
  memset(p, 0, sizeof *p);
  const unsigned NOTIFY = SECCOMP_RET_USER_NOTIF;
  const unsigned ALLOW = SECCOMP_RET_ALLOW;
  const unsigned NOSYS = SECCOMP_RET_ERRNO | (ENOSYS & SECCOMP_RET_DATA);
  int compat_n = (int)(sizeof nc_compat_socket_nrs / sizeof nc_compat_socket_nrs[0]);

  STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, arch));
  /* Not native: the compat ABI, or (impossible) anything else. */
  /* Layout: [0] ld arch, [1] native?, [2] compat?, [3] ret nosys, [4] ld nr,
     [5 .. 4+compat_n] compat socket calls, [5+compat_n] io_uring_setup,
     [6+compat_n] ret allow, [7+compat_n] ret nosys, [8+compat_n] ret notify,
     [9+compat_n] the native section. */
  JUMP(BPF_JMP | BPF_JEQ | BPF_K, NC_NATIVE_ARCH, (unsigned char)(compat_n + 7), 0);
  JUMP(BPF_JMP | BPF_JEQ | BPF_K, NC_COMPAT_ARCH, 1, 0);
  STMT(BPF_RET | BPF_K, NOSYS);
  STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr));
  for (int i = 0; i < compat_n; i++)
    JUMP(BPF_JMP | BPF_JEQ | BPF_K, nc_compat_socket_nrs[i], (unsigned char)(compat_n - i + 2), 0);
  JUMP(BPF_JMP | BPF_JEQ | BPF_K, NC_COMPAT_IO_URING_SETUP, 1, 0);
  STMT(BPF_RET | BPF_K, ALLOW);
  STMT(BPF_RET | BPF_K, NOSYS);       /* io_uring_setup */
  STMT(BPF_RET | BPF_K, NOTIFY);      /* the compat socket calls */
  /* Native. */
  STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr));
#if NC_HAVE_X32
  {
    /* x32 calls carry the x32 bit; everything at or above it is x32.
       Layout from [k] = this jge: [k+1 .. k+x32_n] the x32 socket calls,
       [k+1+x32_n] io_uring_setup, [k+2+x32_n] ret allow,
       [k+3+x32_n] ret nosys, [k+4+x32_n] ret notify, [k+5+x32_n] native. */
    int x32_n = (int)(sizeof nc_x32_socket_nrs / sizeof nc_x32_socket_nrs[0]);
    JUMP(BPF_JMP | BPF_JGE | BPF_K, NC_X32_BIT, 0, (unsigned char)(x32_n + 4));
    for (int i = 0; i < x32_n; i++)
      JUMP(BPF_JMP | BPF_JEQ | BPF_K, NC_X32_BIT | nc_x32_socket_nrs[i],
           (unsigned char)(x32_n - i + 2), 0);
    JUMP(BPF_JMP | BPF_JEQ | BPF_K, NC_X32_BIT | 425U, 1, 0);
    STMT(BPF_RET | BPF_K, ALLOW);
    STMT(BPF_RET | BPF_K, NOSYS);
    STMT(BPF_RET | BPF_K, NOTIFY);
  }
#endif
  JUMP(BPF_JMP | BPF_JEQ | BPF_K, SYS_io_uring_setup, 0, 1);
  STMT(BPF_RET | BPF_K, NOSYS);
  JUMP(BPF_JMP | BPF_JEQ | BPF_K, SYS_connect, 0, 1);
  STMT(BPF_RET | BPF_K, NOTIFY);
  JUMP(BPF_JMP | BPF_JEQ | BPF_K, SYS_sendmsg, 0, 1);
  STMT(BPF_RET | BPF_K, NOTIFY);
  JUMP(BPF_JMP | BPF_JEQ | BPF_K, SYS_sendmmsg, 0, 1);
  STMT(BPF_RET | BPF_K, NOTIFY);
  JUMP(BPF_JMP | BPF_JEQ | BPF_K, SYS_sendto, 1, 0);
  STMT(BPF_RET | BPF_K, ALLOW);
  /* sendto: only a call that names a destination (args[4] != NULL). The
     kernel uses the register value, so a NULL here cannot become an address
     later. */
  STMT(BPF_LD | BPF_W | BPF_ABS, ARG_LO(4));
  JUMP(BPF_JMP | BPF_JEQ | BPF_K, 0, 0, 2);
  STMT(BPF_LD | BPF_W | BPF_ABS, ARG_HI(4));
  JUMP(BPF_JMP | BPF_JEQ | BPF_K, 0, 1, 0);
  STMT(BPF_RET | BPF_K, NOTIFY);
  STMT(BPF_RET | BPF_K, ALLOW);
  if (p->overflow) { errno = E2BIG; return -1; }
  struct sock_fprog fprog = { .len = (unsigned short)p->n, .filter = p->f };
  return (int)syscall(SYS_seccomp, SECCOMP_SET_MODE_FILTER,
                      SECCOMP_FILTER_FLAG_NEW_LISTENER, &fprog);
}
#endif

/* ------------------------------------------------------------------------ */
/* The cover: every pathname socket the host has bound.                     */
/* ------------------------------------------------------------------------ */

struct path_list { char **items; int n, cap; };

static void list_add(struct path_list *l, const char *s) {
  if (l->n == l->cap) {
    int cap = l->cap ? l->cap * 2 : 128;
    char **items = realloc(l->items, (size_t)cap * sizeof *items);
    if (!items) return;
    l->items = items; l->cap = cap;
  }
  char *copy = strdup(s);
  if (copy) l->items[l->n++] = copy;
}

/* The absolute pathnames /proc/self/net/unix lists, read in the host's
   network namespace (before the unshare). */
static void read_host_socket_paths(struct path_list *out) {
  FILE *f = fopen("/proc/self/net/unix", "re");
  if (!f) return;
  char line[PATH_MAX + 256];
  if (!fgets(line, sizeof line, f)) { fclose(f); return; }   /* header */
  while (fgets(line, sizeof line, f)) {
    /* Num RefCount Protocol Flags Type St Inode Path */
    char *p = line;
    int field = 0;
    while (*p && field < 7) {
      while (*p == ' ') p++;
      while (*p && *p != ' ' && *p != '\n') p++;
      field++;
    }
    while (*p == ' ') p++;
    if (*p != '/') continue;
    p[strcspn(p, "\n")] = 0;
    list_add(out, p);
  }
  fclose(f);
}

/* Covers each listed path that is a socket in this (the child's) view with
   /dev/null. The exempt sockets stay. Counts what it covered and what it
   could not cover although it is a socket the action can reach. */
static void cover_host_sockets(const struct path_list *paths, int *hidden, int *failed) {
  *hidden = 0; *failed = 0;
  for (int i = 0; i < paths->n; i++) {
    struct stat st;
    if (stat(paths->items[i], &st) != 0 || !S_ISSOCK(st.st_mode)) continue;
    if (is_exempt(&st)) continue;
    if (mount("/dev/null", paths->items[i], NULL, MS_BIND, NULL) == 0) {
      (*hidden)++;
    } else if (errno != EACCES && errno != ENOENT && errno != EPERM) {
      /* Left reachable: the supervisor refuses and reports a connect to it. */
      (*failed)++;
    }
  }
}

/* Every inherited socket descriptor above 2 is marked close-on-exec: the
   monitor may use what it holds (a harness's tracer connection), the
   action's processes inherit none. */
static void cloexec_inherited_sockets(int keep1, int keep2) {
  int maxfd = (int)sysconf(_SC_OPEN_MAX);
  if (maxfd < 0 || maxfd > 65536) maxfd = 65536;
  for (int fd = 3; fd < maxfd; fd++) {
    if (fd == keep1 || fd == keep2) continue;
    struct stat st;
    if (fstat(fd, &st) != 0) continue;
    if (!S_ISSOCK(st.st_mode)) continue;
    int fl = fcntl(fd, F_GETFD);
    if (fl >= 0) fcntl(fd, F_SETFD, fl | FD_CLOEXEC);
  }
}

static int bring_loopback_up(void) {
  int s = socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, 0);
  if (s < 0) return -1;
  struct ifreq ifr;
  memset(&ifr, 0, sizeof ifr);
  snprintf(ifr.ifr_name, IFNAMSIZ, "lo");
  int rc = ioctl(s, SIOCGIFFLAGS, &ifr);
  if (rc == 0) {
    ifr.ifr_flags |= IFF_UP | IFF_RUNNING;
    rc = ioctl(s, SIOCSIFFLAGS, &ifr);
  }
  close(s);
  return rc;
}

/* ------------------------------------------------------------------------ */
/* The child's set-up.                                                      */
/* ------------------------------------------------------------------------ */

static void child_fail(int ctl, const char *what) {
  char msg[512];
  int n = snprintf(msg, sizeof msg, "F%s: %s", what, strerror(errno));
  write_all(ctl, msg, (size_t)n);
  _exit(0);
}

#if NC_SUPPORTED
/* Runs in the forked child. Returns only when the child is confined and the
   supervisor holds its listener. */
static void confine_child(int ctl, int go, pid_t supervisor, const struct path_list *paths,
                          int with_proxy) {
  if (prctl(PR_SET_PDEATHSIG, SIGKILL) != 0 || getppid() != supervisor) _exit(127);
  uid_t uid = geteuid();
  gid_t gid = getegid();
  if (unshare(CLONE_NEWUSER | CLONE_NEWNET | CLONE_NEWNS) != 0)
    child_fail(ctl, "unshare(user, net, mount)");
  char map[64];
  if (write_map_file("setgroups", "deny") != 0) child_fail(ctl, "setgroups deny");
  snprintf(map, sizeof map, "%u %u 1\n", (unsigned)uid, (unsigned)uid);
  if (write_map_file("uid_map", map) != 0) child_fail(ctl, "uid_map");
  snprintf(map, sizeof map, "%u %u 1\n", (unsigned)gid, (unsigned)gid);
  if (write_map_file("gid_map", map) != 0) child_fail(ctl, "gid_map");
  /* The credential change cleared the parent-death signal and the dumpable
     flag; the supervisor's pidfd_getfd(2) needs the latter. */
  if (prctl(PR_SET_PDEATHSIG, SIGKILL) != 0) child_fail(ctl, "pdeathsig");
  if (getppid() != supervisor) _exit(127);
  if (prctl(PR_SET_DUMPABLE, 1, 0, 0, 0) != 0) child_fail(ctl, "dumpable");
  if (mount(NULL, "/", NULL, MS_REC | MS_PRIVATE, NULL) != 0)
    child_fail(ctl, "make-rprivate");
  if (bring_loopback_up() != 0) child_fail(ctl, "loopback up");
  /* A netFetch action's only way out: the supervisor's egress proxy, on a
     loopback port of this namespace. Bound here, before the filter, and
     handed over by number like the listener. */
  int proxy = -1;
  if (with_proxy) {
    proxy = nep_bind_listener(NEP_PORT);
    if (proxy < 0) child_fail(ctl, "egress proxy listener");
  }
  int hidden = 0, failed = 0;
  cover_host_sockets(paths, &hidden, &failed);
  int diag = socket(AF_NETLINK, SOCK_DGRAM | SOCK_CLOEXEC, NETLINK_SOCK_DIAG);
  if (diag < 0) child_fail(ctl, "sock_diag socket");
  cloexec_inherited_sockets(ctl, go);
  if (proxy >= 0) fcntl(proxy, F_SETFD, FD_CLOEXEC);
  if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0) child_fail(ctl, "no_new_privs");
  int listener = build_and_install_filter();
  if (listener < 0) child_fail(ctl, "seccomp user-notification filter");
  /* From here a sendmsg would reach the (absent) supervisor: hand the two
     descriptors over by NUMBER with plain writes. */
  char msg[96];
  int n = snprintf(msg, sizeof msg, "K%d %d %d %d %d", listener, diag, hidden, failed, proxy);
  if (write_all(ctl, msg, (size_t)n) != 0) _exit(127);
  char ack = 0;
  if (read(go, &ack, 1) != 1 || ack != 'G') _exit(127);
  close(listener);
  close(diag);
  if (proxy >= 0) close(proxy);
  close(ctl);
  close(go);
}
#endif

/* ------------------------------------------------------------------------ */
/* The supervisor's loop.                                                   */
/* ------------------------------------------------------------------------ */

static void forward_signal(int sig) {
  if (nc_child > 0) kill(nc_child, sig);
}

static void exit_like(int status) {
  if (WIFEXITED(status)) _exit(WEXITSTATUS(status));
  if (WIFSIGNALED(status)) {
    int sig = WTERMSIG(status);
    signal(sig, SIG_DFL);
    sigset_t set;
    sigemptyset(&set);
    sigaddset(&set, sig);
    sigprocmask(SIG_UNBLOCK, &set, NULL);
    kill(getpid(), sig);
    _exit(128 + sig);
  }
  _exit(127);
}

static void supervise(pid_t child, int pidfd, int listener) {
  static const int forwarded[] = {SIGTERM, SIGINT, SIGHUP, SIGQUIT, SIGUSR1, SIGUSR2};
  for (size_t i = 0; i < sizeof forwarded / sizeof forwarded[0]; i++) {
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_handler = forward_signal;
    sigemptyset(&sa.sa_mask);
    sigaction(forwarded[i], &sa, NULL);
  }
  int status = 0;
  for (;;) {
    struct pollfd fds[2] = { { listener, POLLIN, 0 }, { pidfd, POLLIN, 0 } };
    int r = poll(fds, 2, -1);
    if (r < 0) {
      if (errno == EINTR) continue;
      break;
    }
    if (fds[0].revents & POLLIN) handle_notification(listener);
    if (fds[1].revents & (POLLIN | POLLHUP)) {
      /* Answer what is already queued, then stop: once the monitor has gone
         the action is over. */
      while (1) {
        struct pollfd q = { listener, POLLIN, 0 };
        if (poll(&q, 1, 0) <= 0 || !(q.revents & POLLIN)) break;
        handle_notification(listener);
      }
      break;
    }
    if (fds[0].revents & (POLLHUP | POLLERR | POLLNVAL)) {
      /* No task holds the filter any more. Wait for the child. */
      break;
    }
  }
  while (waitpid(child, &status, 0) < 0) {
    if (errno != EINTR) { status = 127 << 8; break; }
  }
  /* The egress proxy's connections made before the action ended are decided
     and reported before the report ends (net_egress_proxy_linux.c). */
  if (nc_proxy_started) nep_quiesce(3000);
  pthread_mutex_lock(&nc_report_lock);
  unsigned long suppressed = nc_suppressed, reached_suppressed = nc_reached_suppressed;
  pthread_mutex_unlock(&nc_report_lock);
  if (reached_suppressed > 0) {
    char line[64];
    snprintf(line, sizeof line, "reached-suppressed\t%lu\n", reached_suppressed);
    report_line(line);
  }
  if (suppressed > 0) {
    char line[64];
    snprintf(line, sizeof line, "suppressed\t%lu\n", suppressed);
    report_line(line);
  }
  pthread_mutex_lock(&nc_report_lock);
  int report_failed = nc_report_failed;
  pthread_mutex_unlock(&nc_report_lock);
  if (!report_failed) report_line("end\n");
  close(listener);
  exit_like(status);
}

/* ------------------------------------------------------------------------ */
/* Entry point.                                                             */
/* ------------------------------------------------------------------------ */

static void write_unenforced(const char *cause) {
  char line[640], c[512];
  field_copy(c, sizeof c, cause);
  snprintf(line, sizeof line, "unenforced\t%s\n", c);
  report_line(line);
}

/* Returns 0 in the confined child (run the monitor), 1 in the original
   process when the mechanism could not be set up (run the monitor
   unconfined; the report says why), and -1 when not even the report could be
   opened (errbuf says why; the caller runs unconfined, and the engine, which
   finds no report, treats the action as unenforced). The supervisor never
   returns. `exempt_paths` (`n_exempt` entries) are the sockets left
   reachable: the blessed harness endpoint and the RunQuota endpoint. */
int repro_net_confine_enter(const char *report_path, const char *const *exempt_paths,
                            int n_exempt, const char *const *fetch_dests, int n_fetch,
                            char *errbuf, size_t errcap) {
  if (errbuf && errcap) errbuf[0] = 0;
  nc_report_fd = open(report_path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC | O_APPEND, 0600);
  if (nc_report_fd < 0) {
    if (errbuf) snprintf(errbuf, errcap, "cannot open the network report %s: %s",
                         report_path, strerror(errno));
    return -1;
  }
  report_line("reprobuild-net-denied v1\n");
#if !NC_SUPPORTED
  (void)exempt_paths; (void)n_exempt; (void)fetch_dests; (void)n_fetch;
  write_unenforced("no network-confinement backend for this architecture");
  close(nc_report_fd); nc_report_fd = -1;
  return 1;
#else
  for (int i = 0; exempt_paths && i < n_exempt && nc_n_exempt < NC_MAX_EXEMPT; i++) {
    struct stat st;
    if (exempt_paths[i] && exempt_paths[i][0] && stat(exempt_paths[i], &st) == 0 &&
        S_ISSOCK(st.st_mode)) {
      nc_exempt_dev[nc_n_exempt] = st.st_dev;
      nc_exempt_ino[nc_n_exempt] = st.st_ino;
      nc_n_exempt++;
    }
  }
  struct path_list paths = {0};
  read_host_socket_paths(&paths);
  int ctl[2], go[2];
  if (pipe2(ctl, O_CLOEXEC) != 0) {
    write_unenforced("pipe failed");
    close(nc_report_fd); nc_report_fd = -1;
    return 1;
  }
  if (pipe2(go, O_CLOEXEC) != 0) {
    close(ctl[0]); close(ctl[1]);
    write_unenforced("pipe failed");
    close(nc_report_fd); nc_report_fd = -1;
    return 1;
  }
  fflush(NULL);
  pid_t supervisor = getpid();
  pid_t child = fork();
  if (child < 0) {
    close(ctl[0]); close(ctl[1]); close(go[0]); close(go[1]);
    write_unenforced("fork failed");
    close(nc_report_fd); nc_report_fd = -1;
    return 1;
  }
  if (child == 0) {
    close(ctl[0]); close(go[1]);
    close(nc_report_fd); nc_report_fd = -1;
    confine_child(ctl[1], go[0], supervisor, &paths, n_fetch > 0);
    for (int i = 0; i < paths.n; i++) free(paths.items[i]);
    free(paths.items);
    return 0;
  }
  for (int i = 0; i < paths.n; i++) free(paths.items[i]);
  free(paths.items);
  close(ctl[1]); close(go[0]);
  nc_child = child;
  /* The supervisor's own NETLINK_SOCK_DIAG socket, in the host's namespace:
     with the child's, it tells a socket file nothing binds (answered
     ECONNREFUSED, unreported) from a host socket (refused and reported).
     Created after the fork so the confined child never holds one. Without
     it every such socket is refused and reported, as before. */
  nc_host_diag_fd = socket(AF_NETLINK, SOCK_DGRAM | SOCK_CLOEXEC, NETLINK_SOCK_DIAG);
  int pidfd = (int)syscall(SYS_pidfd_open, child, 0);
  char msg[600];
  ssize_t got = 0;
  for (;;) {
    ssize_t n = read(ctl[0], msg + got, sizeof msg - 1 - (size_t)got);
    if (n < 0 && errno == EINTR) continue;
    if (n <= 0) break;
    got += n;
    if ((size_t)got >= sizeof msg - 1) break;
    /* The child writes its whole message with one write and then blocks on
       `go` (success) or exits (failure), so EOF or a full message ends it. */
    if (msg[0] == 'K') break;
  }
  msg[got > 0 ? got : 0] = 0;
  int listener_num = -1, diag_num = -1, hidden = 0, failed = 0, proxy_num = -1;
  const char *cause = NULL;
  char causebuf[640];
  if (got <= 0) {
    cause = "the confined child exited before it was confined";
  } else if (msg[0] == 'F') {
    snprintf(causebuf, sizeof causebuf, "%s", msg + 1);
    cause = causebuf;
  } else if (sscanf(msg, "K%d %d %d %d %d", &listener_num, &diag_num, &hidden, &failed,
                    &proxy_num) != 5 || (n_fetch > 0) != (proxy_num >= 0)) {
    cause = "malformed hand-over from the confined child";
  } else if (pidfd < 0) {
    snprintf(causebuf, sizeof causebuf, "pidfd_open: %s", strerror(errno));
    cause = causebuf;
  }
  int listener = -1, proxy = -1;
  if (!cause) {
    listener = (int)syscall(SYS_pidfd_getfd, pidfd, listener_num, 0);
    if (listener < 0) {
      snprintf(causebuf, sizeof causebuf, "pidfd_getfd(listener): %s", strerror(errno));
      cause = causebuf;
    } else {
      nc_diag_fd = (int)syscall(SYS_pidfd_getfd, pidfd, diag_num, 0);
      if (nc_diag_fd < 0) {
        snprintf(causebuf, sizeof causebuf, "pidfd_getfd(sock_diag): %s", strerror(errno));
        cause = causebuf;
      }
    }
    if (!cause && proxy_num >= 0) {
      proxy = (int)syscall(SYS_pidfd_getfd, pidfd, proxy_num, 0);
      if (proxy < 0) {
        snprintf(causebuf, sizeof causebuf, "pidfd_getfd(egress proxy): %s", strerror(errno));
        cause = causebuf;
      }
    }
  }
  if (cause) {
    /* Tear the child down and run unconfined. */
    write_all(go[1], "X", 1);
    kill(child, SIGKILL);
    int st;
    while (waitpid(child, &st, 0) < 0 && errno == EINTR) {}
    nc_child = 0;
    if (listener >= 0) close(listener);
    if (proxy >= 0) close(proxy);
    if (nc_diag_fd >= 0) { close(nc_diag_fd); nc_diag_fd = -1; }
    if (nc_host_diag_fd >= 0) { close(nc_host_diag_fd); nc_host_diag_fd = -1; }
    if (pidfd >= 0) close(pidfd);
    close(ctl[0]); close(go[1]);
    write_unenforced(cause);
    close(nc_report_fd); nc_report_fd = -1;
    return 1;
  }
  fcntl(listener, F_SETFD, FD_CLOEXEC);
  fcntl(nc_diag_fd, F_SETFD, FD_CLOEXEC);
  if (proxy >= 0) {
    fcntl(proxy, F_SETFD, FD_CLOEXEC);
    if (nep_start(proxy, fetch_dests, n_fetch, report_proxy_decision) == 0) {
      nc_proxy_started = 1;
    } else {
      /* Without its proxy the action reaches nothing: everything it tries
         is refused and reported, so it is still enforced, and it fails. */
      report_line("refused\tproxy\tthe egress proxy could not start\t0\t\t\n");
    }
  }
  char line[128];
  snprintf(line, sizeof line, "enforced\thidden=%d\tcover-failed=%d\n", hidden, failed);
  report_line(line);
  if (write_all(go[1], "G", 1) != 0) {
    kill(child, SIGKILL);
  }
  close(ctl[0]); close(go[1]);
  supervise(child, pidfd, listener);
  _exit(127);   /* not reached */
#endif
}
