/*
 * net_egress_proxy_linux.c -- the egress proxy of a confined `netFetch`
 * process action.
 *
 * Sandbox-And-Monitoring.md, "Run-time `netFetch` destinations as evidence
 * (SRE-M2)", mechanism 2. A `netFetch` process action is confined exactly as
 * an enforced `netDenied` action is (net_confine_linux.c): its network
 * namespace has no route but its own loopback. Before the confined child
 * installs its filter it binds and listens on 127.0.0.1:<port> inside that
 * namespace, and the supervisor takes the listening socket with
 * pidfd_getfd(2). The supervisor -- still in the HOST's network namespace --
 * runs this proxy on it: it accepts the connections the action makes to the
 * loopback port and connects out from the host's namespace, but only to a
 * destination the action tracks.
 *
 * Two request forms are served, and nothing else:
 *   CONNECT <host>:<port> HTTP/1.x
 *       https. The target is parsed strictly (a host of letters, digits,
 *       '-' and '.', or a bracketed IPv6 literal; a decimal port), matched on
 *       host and port against the https destinations (the path is inside the
 *       tunnel), recorded as https://<host>:<port>, and exactly that host and
 *       port are dialled.
 *   <METHOD> http://<host>[:<port>]/<path> HTTP/1.x
 *       plain http. Matched with its path, and sent on in origin form with
 *       the NORMALIZED path (net_destinations.c), a Host header naming the
 *       URL's authority (the client's own Host is dropped: RFC 9112 section
 *       3.2.2), `Connection: close`, and only the body its Content-Length
 *       declares. Then the upstream's write side is closed, so a second,
 *       pipelined request -- whose path was never matched -- is never sent.
 *       A request with Transfer-Encoding is refused.
 * The request head must use CRLF line ends throughout and a version of
 * exactly HTTP/1.0 or HTTP/1.1. A request that does not match is answered
 * 403 and reported as a refusal; one the proxy cannot read is answered 400
 * and reported too, since it may have been an attempt. Every decision is
 * written to the report BEFORE the client is answered.
 *
 * The match is by NAME (net_destinations.c): the proxy resolves the host
 * itself, on the host. A name may resolve to an address inside the host
 * (loopback, link-local, unspecified), which would reach host services that
 * the confinement hides; such addresses are never dialled for a name, and a
 * granted name that resolves only to them is refused and reported. A
 * destination that IS such an address literal is dialled as written.
 *
 * One detached thread per connection, blocking I/O with timeouts: the
 * supervisor's own loop (the seccomp notifications) never waits on the
 * network. When the action has ended, nep_quiesce() lets every pending
 * connection be decided (and reported) before the supervisor writes the
 * report's `end` line.
 *
 * References: RFC 9110 section 9.3.6 (CONNECT),
 * https://www.rfc-editor.org/rfc/rfc9110#section-9.3.6; RFC 9112 sections
 * 3.2 (request target, Host) and 6 (message body),
 * https://www.rfc-editor.org/rfc/rfc9112.
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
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
#include "net_egress_proxy_linux.h"

#define NEP_HEAD_MAX 16384
#define NEP_URL_MAX 4352
#define NEP_HOST_MAX 256
#define NEP_IO_TIMEOUT_MS 30000
#define NEP_MAX_CONNECTIONS 256

static const char *const *nep_dests = NULL;
static int nep_n_dests = 0;
static nep_report_fn nep_report = NULL;
static pthread_mutex_t nep_lock = PTHREAD_MUTEX_INITIALIZER;
static int nep_active = 0;     /* connections being served */
static int nep_deciding = 0;   /* accepted, not yet decided (and reported) */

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
    char *end = strstr(buf, "\r\n\r\n");
    if (end) return (ssize_t)(end - buf) + 4;
  }
}

/* Every line of the head ends in CRLF, and no CR or LF stands alone. */
static int nep_head_well_formed(const char *head, size_t len) {
  for (size_t i = 0; i < len; i++) {
    if (head[i] == '\r' && (i + 1 >= len || head[i + 1] != '\n')) return 0;
    if (head[i] == '\n' && (i == 0 || head[i - 1] != '\r')) return 0;
    if (head[i] == 0) return 0;
  }
  return 1;
}

/* Is `sa` an address inside the host: loopback, unspecified or link-local
   (IPv4, IPv6, or IPv4-mapped IPv6)? */
static int nep_internal_address(const struct sockaddr *sa) {
  if (sa->sa_family == AF_INET) {
    uint32_t a = ntohl(((const struct sockaddr_in *)sa)->sin_addr.s_addr);
    return (a >> 24) == 127 || a == 0 || (a >> 16) == 0xA9FE;
  }
  if (sa->sa_family == AF_INET6) {
    const struct in6_addr *a = &((const struct sockaddr_in6 *)sa)->sin6_addr;
    if (IN6_IS_ADDR_LOOPBACK(a) || IN6_IS_ADDR_UNSPECIFIED(a) || IN6_IS_ADDR_LINKLOCAL(a))
      return 1;
    if (IN6_IS_ADDR_V4MAPPED(a)) {
      uint32_t v4 = ((uint32_t)a->s6_addr[12] << 24) | ((uint32_t)a->s6_addr[13] << 16) |
                    ((uint32_t)a->s6_addr[14] << 8) | a->s6_addr[15];
      return (v4 >> 24) == 127 || v4 == 0 || (v4 >> 16) == 0xA9FE;
    }
  }
  return 1;   /* any other family: never dialled */
}

/* Is `host` (unbracketed) an IP address literal? */
static int nep_is_literal(const char *host) {
  struct in_addr a4;
  struct in6_addr a6;
  return inet_pton(AF_INET, host, &a4) == 1 || inet_pton(AF_INET6, host, &a6) == 1;
}

/* Connect to host:port from the host's namespace, with a timeout. A name's
   host-internal addresses are skipped. Returns a blocking socket, -1 when
   nothing could be reached, or -2 when the name resolved only to
   host-internal addresses. */
static int nep_connect(const char *host, const char *port) {
  struct addrinfo hints, *res = NULL;
  memset(&hints, 0, sizeof hints);
  hints.ai_family = AF_UNSPEC;
  hints.ai_socktype = SOCK_STREAM;
  if (getaddrinfo(host, port, &hints, &res) != 0 || !res) return -1;
  int literal = nep_is_literal(host);
  int fd = -1, any_external = 0;
  for (struct addrinfo *ai = res; ai; ai = ai->ai_next) {
    if (!literal && nep_internal_address(ai->ai_addr)) continue;
    any_external = 1;
    fd = socket(ai->ai_family, SOCK_STREAM | SOCK_CLOEXEC | SOCK_NONBLOCK, ai->ai_protocol);
    if (fd < 0) continue;
    int ok = connect(fd, ai->ai_addr, ai->ai_addrlen) == 0;
    if (!ok && errno == EINPROGRESS) {
      struct pollfd p = { fd, POLLOUT, 0 };
      int err = 0;
      socklen_t el = sizeof err;
      ok = poll(&p, 1, NEP_IO_TIMEOUT_MS) == 1 &&
           getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &el) == 0 && err == 0;
    }
    if (ok) {
      int fl = fcntl(fd, F_GETFL);
      if (fl >= 0) fcntl(fd, F_SETFL, fl & ~O_NONBLOCK);
      break;
    }
    close(fd);
    fd = -1;
  }
  freeaddrinfo(res);
  if (fd < 0 && !any_external) return -2;
  return fd;
}

/* A connection thread's decision point: the serve functions call
   nep_record() exactly once per request before they block on the network,
   so "deciding" ends with the first record. */
static __thread int nep_thread_deciding = 0;

static void nep_record_hook(void) {
  if (nep_thread_deciding) {
    nep_thread_deciding = 0;
    nep_add(&nep_deciding, -1);
  }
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

/* A decision, to the report, before the client is answered. */
static void nep_record(int reached, const char *what) {
  if (nep_report) nep_report(reached, what);
}

/* Parse an authority "<host>:<port>" strictly: host is letters, digits, '-'
   and '.' (an LDH name or an IPv4 literal), or "[...]" holding hex digits,
   ':' and '.' (an IPv6 literal); port is 1-65535 in decimal. `host` keeps
   the brackets; `bare` is the host as dialled. */
static int nep_parse_authority(const char *auth, size_t len, int default_port,
                               char *host, char *bare, unsigned *port) {
  size_t i = 0, hl;
  if (len > 0 && auth[0] == '[') {
    const char *rb = memchr(auth, ']', len);
    if (!rb) return 0;
    hl = (size_t)(rb - auth) + 1;
    if (hl < 4) return 0;
    for (size_t k = 1; k + 1 < hl; k++) {
      char c = auth[k];
      if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F') ||
            c == ':' || c == '.'))
        return 0;
    }
  } else {
    while (i < len && auth[i] != ':') {
      char c = auth[i];
      if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
            c == '-' || c == '.'))
        return 0;
      i++;
    }
    hl = i;
    if (hl == 0) return 0;
  }
  if (hl >= NEP_HOST_MAX) return 0;
  memcpy(host, auth, hl);
  host[hl] = 0;
  if (host[0] == '[') {
    memcpy(bare, host + 1, hl - 2);
    bare[hl - 2] = 0;
  } else {
    memcpy(bare, host, hl + 1);
  }
  if (hl == len) {
    if (default_port <= 0) return 0;
    *port = (unsigned)default_port;
    return 1;
  }
  if (auth[hl] != ':' || hl + 1 == len || len - hl - 1 > 5) return 0;
  unsigned long p = 0;
  for (size_t k = hl + 1; k < len; k++) {
    if (auth[k] < '0' || auth[k] > '9') return 0;
    p = p * 10 + (unsigned long)(auth[k] - '0');
  }
  if (p == 0 || p > 65535) return 0;
  *port = (unsigned)p;
  return 1;
}

static void nep_refuse_unreadable(int client, const char *what) {
  char w[NEP_URL_MAX];
  snprintf(w, sizeof w, "%.4000s", what);
  nep_record(0, w);
  nep_answer(client, "400 Bad Request");
}

static void nep_serve_connect(int client, const char *target, const char *rest, size_t restlen) {
  char host[NEP_HOST_MAX], bare[NEP_HOST_MAX], url[NEP_URL_MAX], probe[NEP_URL_MAX + 2],
      portstr[8];
  unsigned port = 0;
  if (!nep_parse_authority(target, strlen(target), 0, host, bare, &port)) {
    char w[NEP_URL_MAX];
    snprintf(w, sizeof w, "CONNECT %.4000s", target);
    nep_refuse_unreadable(client, w);
    return;
  }
  snprintf(url, sizeof url, "https://%s:%u", host, port);
  snprintf(probe, sizeof probe, "%s/", url);
  if (!repro_net_dest_matches(nep_dests, nep_n_dests, probe, 0)) {
    nep_record(0, url);
    nep_answer(client, "403 Forbidden");
    return;
  }
  snprintf(portstr, sizeof portstr, "%u", port);
  int up = nep_connect(bare, portstr);
  if (up == -2) {
    char w[NEP_URL_MAX + 64];
    snprintf(w, sizeof w, "%s (resolves only to host-internal addresses)", url);
    nep_record(0, w);
    nep_answer(client, "403 Forbidden");
    return;
  }
  nep_record(1, url);
  if (up < 0) {
    nep_answer(client, "502 Bad Gateway");
    return;
  }
  static const char ok[] = "HTTP/1.1 200 Connection Established\r\n\r\n";
  if (nep_send_all(client, ok, sizeof ok - 1) == 0 &&
      (restlen == 0 || nep_send_all(up, rest, restlen) == 0))
    nep_relay(client, up);
  close(up);
}

/* Is header line `line` (without CRLF) one the proxy drops? Host is
   replaced; the hop-by-hop ones are the proxy's own business. */
static int nep_dropped_header(const char *line, size_t len) {
  static const char *const drop[] = {"host:", "connection:", "proxy-connection:", "keep-alive:",
                                     "proxy-authorization:", "te:", "upgrade:", "trailer:"};
  for (size_t i = 0; i < sizeof drop / sizeof drop[0]; i++) {
    size_t dl = strlen(drop[i]);
    if (len >= dl && strncasecmp(line, drop[i], dl) == 0) return 1;
  }
  return 0;
}

/* The value of header `name` (lower case, with its colon) in the head, or -1
   when absent; -2 when it is not a plain decimal number. */
static long long nep_content_length(const char *headers, size_t hlen, int *has_te) {
  long long result = -1;
  *has_te = 0;
  const char *h = headers, *hend = headers + hlen;
  while (h < hend) {
    const char *eol = memmem(h, (size_t)(hend - h), "\r\n", 2);
    if (!eol || eol == h) break;
    size_t len = (size_t)(eol - h);
    if (len >= 18 && strncasecmp(h, "transfer-encoding:", 18) == 0) *has_te = 1;
    if (len >= 15 && strncasecmp(h, "content-length:", 15) == 0) {
      const char *v = h + 15;
      while (v < eol && (*v == ' ' || *v == '\t')) v++;
      long long n = 0;
      if (v == eol) return -2;
      for (; v < eol && *v != ' ' && *v != '\t'; v++) {
        if (*v < '0' || *v > '9' || n > (1LL << 40)) return -2;
        n = n * 10 + (*v - '0');
      }
      if (result >= 0 && result != n) return -2;
      result = n;
    }
    h = eol + 2;
  }
  return result;
}

static void nep_serve_http(int client, const char *method, const char *target,
                           const char *version, const char *headers, size_t hlen,
                           const char *rest, size_t restlen) {
  char norm[NEP_URL_MAX], reqtarget[NEP_URL_MAX];
  if (strncasecmp(target, "http://", 7) != 0 ||
      !repro_net_url_normalize(target, norm, sizeof norm) ||
      !repro_net_url_request_target(target, reqtarget, sizeof reqtarget)) {
    char w[NEP_URL_MAX];
    snprintf(w, sizeof w, "%.16s %.4000s", method, target);
    nep_refuse_unreadable(client, w);
    return;
  }
  /* The method is a token (RFC 9110 section 9.1). */
  for (const char *m = method; *m; m++) {
    if (!((*m >= 'A' && *m <= 'Z') || *m == '-' || *m == '_')) {
      nep_refuse_unreadable(client, norm);
      return;
    }
  }
  if (!repro_net_dest_matches(nep_dests, nep_n_dests, target, 1)) {
    nep_record(0, norm);
    nep_answer(client, "403 Forbidden");
    return;
  }
  int has_te = 0;
  long long clen = nep_content_length(headers, hlen, &has_te);
  if (has_te || clen == -2) {
    char w[NEP_URL_MAX + 64];
    snprintf(w, sizeof w, "%s (a body the proxy cannot frame)", norm);
    nep_record(0, w);
    nep_answer(client, "411 Length Required");
    return;
  }
  if (clen < 0) clen = 0;
  /* Host and port of the normalized URL: "http://<authority>/<path>". */
  const char *a = norm + 7;
  const char *aend = strchr(a, '/');
  if (!aend) aend = a + strlen(a);
  char host[NEP_HOST_MAX], bare[NEP_HOST_MAX], portstr[8];
  unsigned port = 0;
  if (!nep_parse_authority(a, (size_t)(aend - a), 80, host, bare, &port)) {
    nep_refuse_unreadable(client, norm);
    return;
  }
  snprintf(portstr, sizeof portstr, "%u", port);
  int up = nep_connect(bare, portstr);
  if (up == -2) {
    char w[NEP_URL_MAX + 64];
    snprintf(w, sizeof w, "%s (resolves only to host-internal addresses)", norm);
    nep_record(0, w);
    nep_answer(client, "403 Forbidden");
    return;
  }
  nep_record(1, norm);
  if (up < 0) {
    nep_answer(client, "502 Bad Gateway");
    return;
  }
  char line[NEP_URL_MAX + 600];
  int n = snprintf(line, sizeof line, "%s %s %s\r\nHost: %.*s\r\n", method, reqtarget, version,
                   (int)(aend - a), a);
  int failed = n < 0 || (size_t)n >= sizeof line || nep_send_all(up, line, (size_t)n) != 0;
  const char *h = headers, *hend = headers + hlen;
  while (!failed && h < hend) {
    const char *eol = memmem(h, (size_t)(hend - h), "\r\n", 2);
    if (!eol) break;
    size_t len = (size_t)(eol - h);
    if (len == 0) break;
    if (!nep_dropped_header(h, len)) failed = nep_send_all(up, h, len + 2) != 0;
    h = eol + 2;
  }
  static const char close_hdr[] = "Connection: close\r\n\r\n";
  if (!failed) failed = nep_send_all(up, close_hdr, sizeof close_hdr - 1) != 0;
  /* Exactly the declared body: what arrived with the head, then the rest. */
  long long left = clen;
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
  char *buf = malloc(NEP_HEAD_MAX);
  size_t got = 0;
  ssize_t head = buf ? nep_read_head(client, buf, NEP_HEAD_MAX, &got) : -1;
  if (head > 0) {
    char *eol = strstr(buf, "\r\n");
    if (!nep_head_well_formed(buf, (size_t)head)) {
      nep_refuse_unreadable(client, "a request head with a bare CR or LF");
    } else {
      *eol = 0;
      char *sp1 = strchr(buf, ' ');
      char *sp2 = sp1 ? strchr(sp1 + 1, ' ') : NULL;
      if (!sp1 || !sp2 || strchr(sp2 + 1, ' ') ||
          (strcmp(sp2 + 1, "HTTP/1.1") != 0 && strcmp(sp2 + 1, "HTTP/1.0") != 0)) {
        char w[NEP_URL_MAX];
        snprintf(w, sizeof w, "request %.200s", buf);
        nep_refuse_unreadable(client, w);
      } else {
        *sp1 = 0;
        *sp2 = 0;
        const char *method = buf, *target = sp1 + 1, *version = sp2 + 1;
        const char *headers = eol + 2;
        size_t hlen = (size_t)(buf + head - headers);
        const char *rest = buf + head;
        size_t restlen = got - (size_t)head;
        /* The serve functions record their decision (nep_record) before
           they dial or relay; that record ends the "deciding" count. */
        if (strcmp(method, "CONNECT") == 0)
          nep_serve_connect(client, target, rest, restlen);
        else
          nep_serve_http(client, method, target, version, headers, hlen, rest, restlen);
      }
    }
  } else if (got > 0) {
    nep_refuse_unreadable(client, "a request head that never ended");
  }
  free(buf);
  close(client);
  pthread_mutex_lock(&nep_lock);
  nep_active--;
  pthread_mutex_unlock(&nep_lock);
  return NULL;
}

static void *nep_connection_entry(void *arg) {
  nep_thread_deciding = 1;
  void *r = nep_connection(arg);
  nep_record_hook();   /* a connection that sent nothing decided nothing */
  return r;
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
      nep_record(0, "a connection beyond the proxy's limit");
      nep_answer(c, "503 Service Unavailable");
      close(c);
      continue;
    }
    pthread_t t;
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    if (pthread_create(&t, &attr, nep_connection_entry, (void *)(intptr_t)c) != 0) {
      nep_record(0, "a connection the proxy could not serve");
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

static int nep_listener = -1;
static nep_report_fn nep_user_report = NULL;

static void nep_report_trampoline(int reached, const char *what) {
  /* Report first, then count the request decided, so nep_quiesce() never
     sees "decided" before the line is written. */
  if (nep_user_report) nep_user_report(reached, what);
  nep_record_hook();
}

int nep_start(int listener, const char *const *dests, int n_dests, nep_report_fn report) {
  nep_dests = dests;
  nep_n_dests = n_dests;
  nep_user_report = report;
  nep_report = nep_report_trampoline;
  nep_listener = listener;
  pthread_t t;
  pthread_attr_t attr;
  pthread_attr_init(&attr);
  pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
  int rc = pthread_create(&t, &attr, nep_accept_loop, (void *)(intptr_t)listener);
  pthread_attr_destroy(&attr);
  return rc == 0 ? 0 : -1;
}

void nep_quiesce(int timeout_ms) {
  if (nep_listener < 0) return;
  struct timespec start, now;
  clock_gettime(CLOCK_MONOTONIC, &start);
  for (;;) {
    struct pollfd p = { nep_listener, POLLIN, 0 };
    int pending = poll(&p, 1, 0) > 0 && (p.revents & POLLIN);
    if (!pending && nep_get(&nep_deciding) == 0) break;
    clock_gettime(CLOCK_MONOTONIC, &now);
    long ms = (now.tv_sec - start.tv_sec) * 1000 + (now.tv_nsec - start.tv_nsec) / 1000000;
    if (ms >= timeout_ms) break;
    usleep(5000);
  }
  shutdown(nep_listener, SHUT_RDWR);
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
