/*
 * net_egress_proxy_linux.c -- the egress proxy of a confined `netFetch`
 * process action.
 *
 * Sandbox-And-Monitoring.md, "Run-time `netFetch` destinations as evidence
 * (SRE-M2)", mechanism 2, with the SEC-865 amendments of 2026-12-16. A
 * `netFetch` process action is confined exactly as an enforced `netDenied`
 * action is (net_confine_linux.c): its network namespace has no route but
 * its own loopback. Before the confined child installs its filter it binds
 * and listens on 127.0.0.1:<port> inside that namespace, and the supervisor
 * takes the listening socket with pidfd_getfd(2). The supervisor -- still
 * in the HOST's network namespace -- runs this proxy on it: it accepts the
 * connections the action makes to the loopback port and connects out from
 * the host's namespace, but only to a destination the action tracks, and
 * only to a public address.
 *
 * Two request forms are served, and nothing else (the parsing is
 * net_http_head.c's, which the fuzzer drives):
 *   CONNECT <host>:<port> HTTP/1.x
 *       https. Matched on host and port against the https destinations,
 *       recorded as https://<host>:<port>, and exactly that host and port
 *       are dialled. Inside the tunnel the client picks the TLS server name
 *       and Host: fronting on a shared front end is an accepted limit.
 *   <METHOD> http://<host>[:<port>]/<path> HTTP/1.x
 *       plain http. Matched with its path; sent on with the NORMALIZED
 *       path, a generated Host, the allowlisted fields re-emitted, and
 *       exactly the declared body; then the upstream's write side is
 *       closed, so no second request reaches it.
 *
 * Order of a decision: match the name; a refusal is recorded at once. A
 * granted name is resolved, and its addresses filtered: a non-public
 * address (nhh_public_address) or one of the host's own interface
 * addresses (read at nep_start) is never dialled, and a name left with no
 * address is refused and recorded. A destination host that is an IP
 * literal is refused (the graph audit refuses it too; SEC-844 is to define
 * approval). Only then is the grant recorded and the address dialled. Every
 * decision is in the report before the client is answered.
 *
 * Lifecycle: one detached thread per connection; the accept loop is
 * joinable. nep_quiesce() runs when the action has ended: it waits while
 * the listen backlog holds connections or any accepted one is undecided,
 * then shuts the listener down, joins the accept loop (so every connection
 * it took is counted), and waits for those to be decided -- for at most
 * the given time, which the supervisor sets above the dial timeout.
 *
 * References: RFC 9110 section 9.3.6 (CONNECT),
 * https://www.rfc-editor.org/rfc/rfc9110#section-9.3.6; RFC 9112,
 * https://www.rfc-editor.org/rfc/rfc9112; getifaddrs(3).
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <netdb.h>
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

#include "net_destinations.h"
#include "net_http_head.h"
#include "net_egress_proxy_linux.h"

#define NEP_HEAD_MAX 16384
#define NEP_URL_MAX 4352
#define NEP_IO_TIMEOUT_MS 30000
#define NEP_DIAL_TIMEOUT_MS 10000
#define NEP_MAX_CONNECTIONS 256
#define NEP_MAX_OWN 64

static const char *const *nep_dests = NULL;
static int nep_n_dests = 0;
static nep_report_fn nep_user_report = NULL;
static pthread_mutex_t nep_lock = PTHREAD_MUTEX_INITIALIZER;
static int nep_active = 0;     /* connections being served */
static int nep_deciding = 0;   /* taken by accept, not yet decided (and reported) */
static int nep_listener = -1;
static pthread_t nep_accept_thread;
static int nep_accept_started = 0;
/* The host's own interface addresses, never dialled. */
static struct sockaddr_storage nep_own[NEP_MAX_OWN];
static int nep_n_own = 0;

static void nep_add(int *counter, int delta) {
  pthread_mutex_lock(&nep_lock);
  *counter += delta;
  pthread_mutex_unlock(&nep_lock);
}

static int nep_get(const int *counter) {
  pthread_mutex_lock(&nep_lock);
  int v = *counter;
  pthread_mutex_unlock(&nep_lock);
  return v;
}

/* A connection thread's decision ends its "deciding" count, once. */
static __thread int nep_thread_deciding = 0;

static void nep_decided(void) {
  if (nep_thread_deciding) {
    nep_thread_deciding = 0;
    nep_add(&nep_deciding, -1);
  }
}

/* A decision, to the report, then counted decided. */
static void nep_record(int reached, const char *what) {
  if (nep_user_report) nep_user_report(reached, what);
  nep_decided();
}

static int nep_send_all(int fd, const char *buf, size_t len) {
  while (len > 0) {
    ssize_t n = send(fd, buf, len, MSG_NOSIGNAL);
    if (n < 0) {
      if (errno == EINTR) continue;
      return -1;
    }
    buf += n;
    len -= (size_t)n;
  }
  return 0;
}

static void nep_answer(int fd, const char *status) {
  char msg[160];
  int n = snprintf(msg, sizeof msg,
                   "HTTP/1.1 %s\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", status);
  nep_send_all(fd, msg, (size_t)n);
}

static void nep_refuse(int client, const char *what, const char *status) {
  char w[NEP_URL_MAX + 128];
  snprintf(w, sizeof w, "%.4300s", what);
  nep_record(0, w);
  nep_answer(client, status);
}

/* Read the request head, through its blank line. Returns the head's length;
   bytes read past it stay in buf[head .. *got). -1 on timeout, EOF or an
   oversized head. */
static ssize_t nep_read_head(int fd, char *buf, size_t cap, size_t *got) {
  *got = 0;
  for (;;) {
    struct pollfd p = { fd, POLLIN, 0 };
    int r = poll(&p, 1, NEP_IO_TIMEOUT_MS);
    if (r < 0 && errno == EINTR) continue;
    if (r <= 0) return -1;
    if (*got + 1 >= cap) return -1;
    ssize_t n = recv(fd, buf + *got, cap - 1 - *got, 0);
    if (n < 0 && errno == EINTR) continue;
    if (n <= 0) return -1;
    *got += (size_t)n;
    buf[*got] = 0;
    if (memchr(buf, 0, *got)) return -1;      /* a NUL: never a head */
    char *end = strstr(buf, "\r\n\r\n");
    if (end) return (ssize_t)(end - buf) + 4;
  }
}

static void nep_read_own_addresses(void) {
  struct ifaddrs *ifs = NULL;
  nep_n_own = 0;
  if (getifaddrs(&ifs) != 0) return;
  for (struct ifaddrs *i = ifs; i && nep_n_own < NEP_MAX_OWN; i = i->ifa_next) {
    if (!i->ifa_addr) continue;
    int fam = i->ifa_addr->sa_family;
    if (fam != AF_INET && fam != AF_INET6) continue;
    memset(&nep_own[nep_n_own], 0, sizeof nep_own[0]);
    memcpy(&nep_own[nep_n_own], i->ifa_addr,
           fam == AF_INET ? sizeof(struct sockaddr_in) : sizeof(struct sockaddr_in6));
    nep_n_own++;
  }
  freeifaddrs(ifs);
}

static int nep_own_address(const struct sockaddr *sa) {
  for (int k = 0; k < nep_n_own; k++) {
    const struct sockaddr *o = (const struct sockaddr *)&nep_own[k];
    if (o->sa_family != sa->sa_family) continue;
    if (sa->sa_family == AF_INET &&
        ((const struct sockaddr_in *)o)->sin_addr.s_addr ==
            ((const struct sockaddr_in *)sa)->sin_addr.s_addr)
      return 1;
    if (sa->sa_family == AF_INET6 &&
        memcmp(&((const struct sockaddr_in6 *)o)->sin6_addr,
               &((const struct sockaddr_in6 *)sa)->sin6_addr, 16) == 0)
      return 1;
  }
  return 0;
}

static int nep_is_literal(const char *host) {
  struct in_addr a4;
  struct in6_addr a6;
  return inet_pton(AF_INET, host, &a4) == 1 || inet_pton(AF_INET6, host, &a6) == 1;
}

/* Resolve host:port and keep only the addresses that may be dialled. */
static struct addrinfo *nep_resolve(const char *host, const char *port, int *any) {
  struct addrinfo hints, *res = NULL;
  memset(&hints, 0, sizeof hints);
  hints.ai_family = AF_UNSPEC;
  hints.ai_socktype = SOCK_STREAM;
  *any = 0;
  if (getaddrinfo(host, port, &hints, &res) != 0 || !res) return NULL;
  *any = 1;
  return res;
}

/* Dial the first permitted address of res; -1 when none could be reached. */
static int nep_dial(struct addrinfo *res) {
  int fd = -1;
  for (struct addrinfo *ai = res; ai; ai = ai->ai_next) {
    if (!nhh_public_address(ai->ai_addr) || nep_own_address(ai->ai_addr)) continue;
    fd = socket(ai->ai_family, SOCK_STREAM | SOCK_CLOEXEC | SOCK_NONBLOCK, ai->ai_protocol);
    if (fd < 0) continue;
    int ok = connect(fd, ai->ai_addr, ai->ai_addrlen) == 0;
    if (!ok && errno == EINPROGRESS) {
      struct pollfd p = { fd, POLLOUT, 0 };
      int err = 0;
      socklen_t el = sizeof err;
      ok = poll(&p, 1, NEP_DIAL_TIMEOUT_MS) == 1 &&
           getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &el) == 0 && err == 0;
    }
    if (ok) {
      int fl = fcntl(fd, F_GETFL);
      if (fl >= 0) fcntl(fd, F_SETFL, fl & ~O_NONBLOCK);
      return fd;
    }
    close(fd);
    fd = -1;
  }
  return -1;
}

static int nep_has_permitted(struct addrinfo *res) {
  for (struct addrinfo *ai = res; ai; ai = ai->ai_next)
    if (nhh_public_address(ai->ai_addr) && !nep_own_address(ai->ai_addr)) return 1;
  return 0;
}

/* Resolve a granted name and record the decision: the grant (then return
   the dialled socket, or -1 after a 502), or the refusal (-1 after a 403).
   `shown` is what the report names. */
static int nep_grant_and_dial(int client, const char *bare, unsigned port, const char *shown) {
  char portstr[8];
  snprintf(portstr, sizeof portstr, "%u", port);
  if (nep_is_literal(bare)) {
    char w[NEP_URL_MAX + 96];
    snprintf(w, sizeof w, "%s (an IP-address literal destination)", shown);
    nep_refuse(client, w, "403 Forbidden");
    return -1;
  }
  int any = 0;
  struct addrinfo *res = nep_resolve(bare, portstr, &any);
  if (res && !nep_has_permitted(res)) {
    freeaddrinfo(res);
    char w[NEP_URL_MAX + 96];
    snprintf(w, sizeof w, "%s (resolves only to non-public or host addresses)", shown);
    nep_refuse(client, w, "403 Forbidden");
    return -1;
  }
  nep_record(1, shown);
  if (!res) {
    nep_answer(client, "502 Bad Gateway");
    return -1;
  }
  int up = nep_dial(res);
  freeaddrinfo(res);
  if (up < 0) nep_answer(client, "502 Bad Gateway");
  return up;
}

/* Copy bytes from `from` to `to` until `from` ends. */
static void nep_pump(int from, int to) {
  char buf[16384];
  for (;;) {
    ssize_t n = recv(from, buf, sizeof buf, 0);
    if (n < 0 && errno == EINTR) continue;
    if (n <= 0 || nep_send_all(to, buf, (size_t)n) != 0) break;
  }
  shutdown(to, SHUT_WR);
}

/* Copy bytes both ways until both directions have ended (a CONNECT tunnel). */
static void nep_relay(int a, int b) {
  char buf[16384];
  int a_open = 1, b_open = 1;
  while (a_open || b_open) {
    struct pollfd p[2] = { { a, a_open ? POLLIN : 0, 0 }, { b, b_open ? POLLIN : 0, 0 } };
    int r = poll(p, 2, -1);
    if (r < 0) {
      if (errno == EINTR) continue;
      return;
    }
    for (int i = 0; i < 2; i++) {
      if (!(p[i].revents & (POLLIN | POLLHUP | POLLERR))) continue;
      int from = i == 0 ? a : b, to = i == 0 ? b : a;
      ssize_t n = recv(from, buf, sizeof buf, 0);
      if (n < 0 && errno == EINTR) continue;
      if (n <= 0 || nep_send_all(to, buf, (size_t)n) != 0) {
        shutdown(to, SHUT_WR);
        if (i == 0) a_open = 0; else b_open = 0;
      }
    }
  }
}

static void nep_serve_connect(int client, const struct nhh_request *r, const char *rest,
                              size_t restlen) {
  char host[NHH_HOST_MAX], bare[NHH_HOST_MAX], url[NEP_URL_MAX], probe[NEP_URL_MAX + 2];
  unsigned port = 0;
  if (!nhh_parse_authority(r->target, strlen(r->target), 0, host, bare, &port)) {
    char w[NEP_URL_MAX];
    snprintf(w, sizeof w, "CONNECT %.4000s", r->target);
    nep_refuse(client, w, "400 Bad Request");
    return;
  }
  snprintf(url, sizeof url, "https://%s:%u", host, port);
  snprintf(probe, sizeof probe, "%s/", url);
  if (!repro_net_dest_matches(nep_dests, nep_n_dests, probe, 0)) {
    nep_refuse(client, url, "403 Forbidden");
    return;
  }
  int up = nep_grant_and_dial(client, bare, port, url);
  if (up < 0) return;
  static const char ok[] = "HTTP/1.1 200 Connection Established\r\n\r\n";
  if (nep_send_all(client, ok, sizeof ok - 1) == 0 &&
      (restlen == 0 || nep_send_all(up, rest, restlen) == 0))
    nep_relay(client, up);
  close(up);
}

static void nep_serve_http(int client, const struct nhh_request *r, const char *rest,
                           size_t restlen) {
  char norm[NEP_URL_MAX], reqtarget[NEP_URL_MAX];
  if (strncasecmp(r->target, "http://", 7) != 0 ||
      !repro_net_url_normalize(r->target, norm, sizeof norm) ||
      !repro_net_url_request_target(r->target, reqtarget, sizeof reqtarget)) {
    char w[NEP_URL_MAX];
    snprintf(w, sizeof w, "%.16s %.4000s", r->method, r->target);
    nep_refuse(client, w, "400 Bad Request");
    return;
  }
  if (!repro_net_dest_matches(nep_dests, nep_n_dests, r->target, 1)) {
    nep_refuse(client, norm, "403 Forbidden");
    return;
  }
  /* Host and port of the normalized URL: "http://<authority>/<path>". */
  const char *a = norm + 7;
  const char *aend = strchr(a, '/');
  if (!aend) aend = a + strlen(a);
  char host[NHH_HOST_MAX], bare[NHH_HOST_MAX], authority[NHH_HOST_MAX + 8];
  unsigned port = 0;
  if (!nhh_parse_authority(a, (size_t)(aend - a), 80, host, bare, &port)) {
    nep_refuse(client, norm, "400 Bad Request");
    return;
  }
  snprintf(authority, sizeof authority, "%.*s", (int)(aend - a), a);
  char head[NEP_HEAD_MAX + NEP_URL_MAX];
  int hl = nhh_emit_request(r, reqtarget, authority, head, sizeof head);
  if (hl < 0) {
    nep_refuse(client, norm, "400 Bad Request");
    return;
  }
  int up = nep_grant_and_dial(client, bare, port, norm);
  if (up < 0) return;
  int failed = nep_send_all(up, head, (size_t)hl) != 0;
  /* Exactly the declared body: what arrived with the head, then the rest. */
  long long left = r->content_length > 0 ? r->content_length : 0;
  size_t first = restlen < (unsigned long long)left ? restlen : (size_t)left;
  if (!failed && first > 0) failed = nep_send_all(up, rest, first) != 0;
  left -= (long long)first;
  char buf[16384];
  while (!failed && left > 0) {
    struct pollfd p = { client, POLLIN, 0 };
    if (poll(&p, 1, NEP_IO_TIMEOUT_MS) <= 0) { failed = 1; break; }
    ssize_t got = recv(client, buf, left < (long long)sizeof buf ? (size_t)left : sizeof buf, 0);
    if (got < 0 && errno == EINTR) continue;
    if (got <= 0) { failed = 1; break; }
    failed = nep_send_all(up, buf, (size_t)got) != 0;
    left -= got;
  }
  if (!failed) {
    /* No second request reaches the server: its write side ends here. */
    shutdown(up, SHUT_WR);
    nep_pump(up, client);
  }
  close(up);
}

static void *nep_connection(void *arg) {
  int client = (int)(intptr_t)arg;
  nep_thread_deciding = 1;
  char *buf = malloc(NEP_HEAD_MAX);
  size_t got = 0;
  ssize_t head = buf ? nep_read_head(client, buf, NEP_HEAD_MAX, &got) : -1;
  if (head > 0) {
    struct nhh_request r;
    char rest[NEP_HEAD_MAX];
    size_t restlen = got - (size_t)head;
    memcpy(rest, buf + head, restlen);
    int st = nhh_parse_request(buf, (size_t)head, &r);
    if (st == NHH_BAD) {
      char w[NEP_URL_MAX];
      snprintf(w, sizeof w, "a request the proxy will not read: %s", r.why);
      nep_refuse(client, w, "400 Bad Request");
    } else if (st == NHH_LENGTH) {
      nep_refuse(client, "a request with Transfer-Encoding", "411 Length Required");
    } else if (strcmp(r.method, "CONNECT") == 0) {
      nep_serve_connect(client, &r, rest, restlen);
    } else {
      nep_serve_http(client, &r, rest, restlen);
    }
  } else if (got > 0) {
    nep_refuse(client, "a request head that never ended", "400 Bad Request");
  }
  nep_decided();   /* a connection that sent nothing decided nothing */
  free(buf);
  close(client);
  nep_add(&nep_active, -1);
  return NULL;
}

static void *nep_accept_loop(void *arg) {
  int listener = (int)(intptr_t)arg;
  for (;;) {
    int c = accept4(listener, NULL, NULL, SOCK_CLOEXEC);
    if (c < 0) {
      if (errno == EINTR || errno == ECONNABORTED) continue;
      if (errno == EMFILE || errno == ENFILE || errno == ENOBUFS || errno == ENOMEM) {
        usleep(10000);
        continue;
      }
      return NULL;   /* nep_quiesce() shut the listener down */
    }
    pthread_mutex_lock(&nep_lock);
    int full = nep_active >= NEP_MAX_CONNECTIONS;
    if (!full) { nep_active++; nep_deciding++; }
    pthread_mutex_unlock(&nep_lock);
    if (full) {
      if (nep_user_report) nep_user_report(0, "a connection beyond the proxy's limit");
      nep_answer(c, "503 Service Unavailable");
      close(c);
      continue;
    }
    pthread_t t;
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    if (pthread_create(&t, &attr, nep_connection, (void *)(intptr_t)c) != 0) {
      if (nep_user_report) nep_user_report(0, "a connection the proxy could not serve");
      nep_answer(c, "503 Service Unavailable");
      close(c);
      pthread_mutex_lock(&nep_lock);
      nep_active--;
      nep_deciding--;
      pthread_mutex_unlock(&nep_lock);
    }
    pthread_attr_destroy(&attr);
  }
}

int nep_start(int listener, const char *const *dests, int n_dests, nep_report_fn report) {
  nep_dests = dests;
  nep_n_dests = n_dests;
  nep_user_report = report;
  nep_listener = listener;
  nep_read_own_addresses();
  if (pthread_create(&nep_accept_thread, NULL, nep_accept_loop,
                     (void *)(intptr_t)listener) != 0)
    return -1;
  nep_accept_started = 1;
  return 0;
}

static long nep_ms_since(const struct timespec *start) {
  struct timespec now;
  clock_gettime(CLOCK_MONOTONIC, &now);
  return (now.tv_sec - start->tv_sec) * 1000 + (now.tv_nsec - start->tv_nsec) / 1000000;
}

void nep_quiesce(int timeout_ms) {
  if (!nep_accept_started) return;
  struct timespec start;
  clock_gettime(CLOCK_MONOTONIC, &start);
  /* Let the accept loop take what is in the backlog, and decide it. */
  for (;;) {
    struct pollfd p = { nep_listener, POLLIN, 0 };
    int pending = poll(&p, 1, 0) > 0 && (p.revents & POLLIN);
    if (!pending && nep_get(&nep_deciding) == 0) break;
    if (nep_ms_since(&start) >= timeout_ms) break;
    usleep(5000);
  }
  /* Stop accepting; once the loop has returned, every connection it took
     is counted, so the wait below covers them all. */
  shutdown(nep_listener, SHUT_RDWR);
  pthread_join(nep_accept_thread, NULL);
  nep_accept_started = 0;
  while (nep_get(&nep_deciding) > 0 && nep_ms_since(&start) < timeout_ms) usleep(5000);
}

int nep_bind_listener(unsigned port) {
  int fd = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
  if (fd < 0) return -1;
  struct sockaddr_in sa;
  memset(&sa, 0, sizeof sa);
  sa.sin_family = AF_INET;
  sa.sin_port = htons((unsigned short)port);
  sa.sin_addr.s_addr = htonl(0x7f000001);
  if (bind(fd, (struct sockaddr *)&sa, sizeof sa) != 0 || listen(fd, 128) != 0) {
    close(fd);
    return -1;
  }
  return fd;
}
