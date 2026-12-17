/*
 * net_http_head.c -- the egress proxy's request parsing, as pure functions.
 *
 * Sandbox-And-Monitoring.md, "Run-time `netFetch` destinations as evidence
 * (SRE-M2)", mechanism 2, with the SEC-865 amendments of 2026-12-16. Kept
 * apart from the proxy's sockets and threads (net_egress_proxy_linux.c) so
 * that a fuzzer drives exactly the code the proxy runs
 * (tests/fuzz/net_proxy_fuzz.c).
 *
 * A request head is read strictly:
 *   request-line = method SP request-target SP HTTP-version CRLF
 *       method: a token; HTTP-version exactly "HTTP/1.0" or "HTTP/1.1";
 *       request-target: visible ASCII, no SP.
 *   header-line  = field-name ":" OWS field-value OWS CRLF
 *       field-name: a token (RFC 9110 section 5.6.2), so no whitespace
 *       before the colon; no line may start with SP or HT (obs-fold, RFC
 *       9112 section 5.2, is refused); field-value: VCHAR, SP, HT and
 *       obs-text, nothing else.
 *   Transfer-Encoding is refused (411); Content-Length must be one field,
 *   once, of digits only.
 * The proxy never forwards the client's lines as written: nhh_emit_request
 * re-emits the allowlisted end-to-end fields, after a Host it generates
 * from the matched URL's authority.
 *
 * References: RFC 9110 sections 5.5, 5.6.2,
 * https://www.rfc-editor.org/rfc/rfc9110; RFC 9112 sections 3, 5, 6.3,
 * https://www.rfc-editor.org/rfc/rfc9112; IANA special-purpose address
 * registries, https://www.iana.org/assignments/iana-ipv4-special-registry
 * and https://www.iana.org/assignments/iana-ipv6-special-registry.
 */
#include <arpa/inet.h>
#include <netinet/in.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <strings.h>

#include "net_http_head.h"

static int nhh_tchar(unsigned char c) {
  if ((c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')) return 1;
  return c != 0 && strchr("!#$%&'*+-.^_`|~", c) != NULL;
}

static int nhh_value_char(unsigned char c) {
  return c == ' ' || c == '\t' || (c >= 0x21 && c <= 0x7e) || c >= 0x80;
}

int nhh_parse_request(char *buf, size_t len, struct nhh_request *r) {
  memset(r, 0, sizeof *r);
  r->content_length = -1;
  if (len < 4 || memcmp(buf + len - 4, "\r\n\r\n", 4) != 0) {
    r->why = "a request head that does not end in CRLF CRLF";
    return NHH_BAD;
  }
  /* Every CR is followed by LF, every LF follows a CR, and there is no NUL. */
  for (size_t i = 0; i < len; i++) {
    if (buf[i] == 0 || (buf[i] == '\r' && (i + 1 >= len || buf[i + 1] != '\n')) ||
        (buf[i] == '\n' && (i == 0 || buf[i - 1] != '\r'))) {
      r->why = "a request head with a NUL, a bare CR or a bare LF";
      return NHH_BAD;
    }
  }
  char *line = buf;
  char *end = buf + len - 2;   /* the final empty line's CR */
  /* Request line. */
  char *eol = strstr(line, "\r\n");
  *eol = 0;
  char *sp1 = strchr(line, ' ');
  char *sp2 = sp1 ? strchr(sp1 + 1, ' ') : NULL;
  if (!sp1 || !sp2 || strchr(sp2 + 1, ' ') || sp1 == line || sp2 == sp1 + 1) {
    r->why = "a request line that is not three fields";
    return NHH_BAD;
  }
  *sp1 = 0;
  *sp2 = 0;
  r->method = line;
  r->target = sp1 + 1;
  r->version = sp2 + 1;
  for (const char *m = r->method; *m; m++)
    if (!nhh_tchar((unsigned char)*m)) { r->why = "a method that is not a token"; return NHH_BAD; }
  for (const char *t = r->target; *t; t++)
    if ((unsigned char)*t <= 0x20 || (unsigned char)*t >= 0x7f) {
      r->why = "a request target with a control or non-ASCII byte";
      return NHH_BAD;
    }
  if (strcmp(r->version, "HTTP/1.1") != 0 && strcmp(r->version, "HTTP/1.0") != 0) {
    r->why = "a version other than HTTP/1.0 or HTTP/1.1";
    return NHH_BAD;
  }
  /* Header lines. */
  line = eol + 2;
  while (line < end) {
    eol = strstr(line, "\r\n");
    *eol = 0;
    if (*line == ' ' || *line == '\t') {
      r->why = "an obs-fold continuation or leading whitespace";
      return NHH_BAD;
    }
    char *colon = strchr(line, ':');
    if (!colon || colon == line) { r->why = "a header line without a field name"; return NHH_BAD; }
    for (char *n = line; n < colon; n++)
      if (!nhh_tchar((unsigned char)*n)) {
        r->why = "a field name that is not a token (whitespace before the colon?)";
        return NHH_BAD;
      }
    *colon = 0;
    char *v = colon + 1;
    while (*v == ' ' || *v == '\t') v++;
    char *ve = v + strlen(v);
    while (ve > v && (ve[-1] == ' ' || ve[-1] == '\t')) ve--;
    *ve = 0;
    for (char *c = v; *c; c++)
      if (!nhh_value_char((unsigned char)*c)) { r->why = "a field value with a control byte"; return NHH_BAD; }
    if (strcasecmp(line, "transfer-encoding") == 0) {
      r->why = "Transfer-Encoding";
      return NHH_LENGTH;
    }
    if (strcasecmp(line, "content-length") == 0) {
      if (r->content_length >= 0) { r->why = "Content-Length given twice"; return NHH_BAD; }
      if (!*v) { r->why = "an empty Content-Length"; return NHH_BAD; }
      long long n = 0;
      for (char *c = v; *c; c++) {
        if (*c < '0' || *c > '9') { r->why = "a Content-Length that is not digits"; return NHH_BAD; }
        if (n > (1LL << 40)) { r->why = "a Content-Length beyond the proxy's limit"; return NHH_BAD; }
        n = n * 10 + (*c - '0');
      }
      r->content_length = n;
    }
    if (r->n_headers >= NHH_MAX_HEADERS) { r->why = "too many header lines"; return NHH_BAD; }
    r->headers[r->n_headers].name = line;
    r->headers[r->n_headers].value = v;
    r->n_headers++;
    line = eol + 2;
  }
  return NHH_OK;
}

int nhh_parse_authority(const char *auth, size_t len, int default_port,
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
  if (hl >= NHH_HOST_MAX) return 0;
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

/* The end-to-end fields the proxy forwards; everything else is dropped. */
static const char *const nhh_allow[] = {
  "accept", "accept-encoding", "accept-language", "user-agent", "if-none-match",
  "if-modified-since", "range", "if-range", "authorization", "content-type",
  "content-length"};

static int nhh_allowed(const char *name) {
  for (size_t i = 0; i < sizeof nhh_allow / sizeof nhh_allow[0]; i++)
    if (strcasecmp(name, nhh_allow[i]) == 0) return 1;
  return 0;
}

int nhh_emit_request(const struct nhh_request *r, const char *target,
                     const char *authority, char *out, size_t cap) {
  size_t used = 0;
  int n = snprintf(out, cap, "%s %s %s\r\nHost: %s\r\n", r->method, target, r->version,
                   authority);
  if (n < 0 || (size_t)n >= cap) return -1;
  used = (size_t)n;
  for (int i = 0; i < r->n_headers; i++) {
    if (!nhh_allowed(r->headers[i].name)) continue;
    n = snprintf(out + used, cap - used, "%s: %s\r\n", r->headers[i].name, r->headers[i].value);
    if (n < 0 || (size_t)n >= cap - used) return -1;
    used += (size_t)n;
  }
  n = snprintf(out + used, cap - used, "Connection: close\r\n\r\n");
  if (n < 0 || (size_t)n >= cap - used) return -1;
  return (int)(used + (size_t)n);
}

/* IPv4 address v (host order) in a non-public range? */
static int nhh_v4_private(uint32_t v) {
  uint8_t a = (uint8_t)(v >> 24), b = (uint8_t)(v >> 16);
  if (a == 0 || a == 10 || a == 127) return 1;                 /* 0/8, 10/8, 127/8 */
  if (a == 100 && (b & 0xC0) == 64) return 1;                  /* 100.64/10 */
  if (a == 169 && b == 254) return 1;                          /* 169.254/16 */
  if (a == 172 && (b & 0xF0) == 16) return 1;                  /* 172.16/12 */
  if (a == 192 && b == 168) return 1;                          /* 192.168/16 */
  if (a >= 224) return 1;                                      /* 224/4, 240/4 */
  return 0;
}

int nhh_public_address(const struct sockaddr *sa) {
  if (sa->sa_family == AF_INET) {
    uint32_t v = ntohl(((const struct sockaddr_in *)sa)->sin_addr.s_addr);
    return !nhh_v4_private(v);
  }
  if (sa->sa_family == AF_INET6) {
    const uint8_t *a = ((const struct sockaddr_in6 *)sa)->sin6_addr.s6_addr;
    static const uint8_t zero12[12] = {0};
    static const uint8_t mapped[12] = {0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff};
    static const uint8_t nat64[12] = {0x00, 0x64, 0xff, 0x9b, 0, 0, 0, 0, 0, 0, 0, 0};
    if (memcmp(a, zero12, 12) == 0) return 0;                  /* ::/96: ::, ::1, IPv4-compatible */
    if (memcmp(a, mapped, 12) == 0) return 0;                  /* ::ffff:0:0/96 */
    if (memcmp(a, nat64, 12) == 0) return 0;                   /* 64:ff9b::/96 */
    if (a[0] == 0x20 && a[1] == 0x02) return 0;                /* 2002::/16 (6to4) */
    if ((a[0] & 0xFE) == 0xFC) return 0;                       /* fc00::/7 */
    if (a[0] == 0xFE && (a[1] & 0xC0) == 0x80) return 0;       /* fe80::/10 */
    if (a[0] == 0xFE && (a[1] & 0xC0) == 0xC0) return 0;       /* fec0::/10 */
    if (a[0] == 0xFF) return 0;                                /* ff00::/8 */
    return 1;
  }
  return 0;
}
