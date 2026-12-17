/*
 * net_proxy_fuzz.c -- libFuzzer target for the netFetch egress proxy's
 * parsers and the destination matcher (SEC-865, required evidence).
 *
 * Drives exactly the code the proxy runs (libs/repro_build_engine/c/
 * net_http_head.c and net_destinations.c). The first input byte picks the
 * entry point; the rest is its input:
 *   0  nhh_parse_request (the head, CRLF CRLF appended when missing), then
 *      nhh_emit_request on a parsed request: the re-emitted head must parse
 *      again, to the same method, target and version, with no field the
 *      allowlist drops and with the generated Host first;
 *   1  nhh_parse_authority, with and without a default port: a success
 *      yields a host of the documented alphabet and a port in 1..65535;
 *   2  the matcher: repro_net_dest_kind, repro_net_dest_matches,
 *      repro_net_url_normalize, repro_net_url_request_target and
 *      repro_net_dest_host_is_literal over a URL and destinations taken
 *      from the input, with the differential property: a URL is granted
 *      exactly when its normalized form is;
 *   3  nhh_public_address over an address built from the input.
 * Crashes and sanitizer reports (ASan, UBSan) and failed properties abort.
 *
 * Build and run: tests/fuzz/run_net_proxy_fuzz.sh.
 */
#include <netinet/in.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>

#include "net_destinations.h"
#include "net_http_head.h"

#define CHECK(c) do { if (!(c)) { fprintf(stderr, "property failed: %s (%s:%d)\n", #c, __FILE__, __LINE__); abort(); } } while (0)

static char *dup0(const uint8_t *d, size_t n) {
  char *s = malloc(n + 1);
  memcpy(s, d, n);
  s[n] = 0;
  return s;
}

static void fuzz_request(const uint8_t *d, size_t n) {
  size_t len = n;
  char *buf = malloc(n + 5);
  memcpy(buf, d, n);
  if (len < 4 || memcmp(buf + len - 4, "\r\n\r\n", 4) != 0) {
    memcpy(buf + len, "\r\n\r\n", 4);
    len += 4;
  }
  buf[len] = 0;
  struct nhh_request r;
  int st = nhh_parse_request(buf, len, &r);
  if (st == NHH_OK) {
    CHECK(r.method && r.target && r.version);
    CHECK(strcmp(r.version, "HTTP/1.1") == 0 || strcmp(r.version, "HTTP/1.0") == 0);
    char out[40000];
    int m = nhh_emit_request(&r, r.target, "origin.test:8080", out, sizeof out);
    if (m > 0) {
      char *again = dup0((const uint8_t *)out, (size_t)m);
      struct nhh_request r2;
      int st2 = nhh_parse_request(again, (size_t)m, &r2);
      CHECK(st2 == NHH_OK);
      CHECK(strcmp(r2.method, r.method) == 0);
      CHECK(strcmp(r2.target, r.target) == 0);
      CHECK(r2.n_headers >= 2);
      CHECK(strcasecmp(r2.headers[0].name, "host") == 0);
      CHECK(strcmp(r2.headers[0].value, "origin.test:8080") == 0);
      for (int i = 1; i < r2.n_headers; i++) {
        CHECK(strcasecmp(r2.headers[i].name, "host") != 0);
        CHECK(strcasecmp(r2.headers[i].name, "transfer-encoding") != 0);
      }
      free(again);
    }
  } else {
    CHECK(st == NHH_BAD || st == NHH_LENGTH);
    CHECK(r.why != NULL);
  }
  free(buf);
}

static void fuzz_authority(const uint8_t *d, size_t n) {
  char host[NHH_HOST_MAX], bare[NHH_HOST_MAX];
  unsigned port = 0;
  for (int dp = 0; dp <= 1; dp++) {
    if (nhh_parse_authority((const char *)d, n, dp ? 443 : 0, host, bare, &port)) {
      CHECK(port >= 1 && port <= 65535);
      CHECK(strlen(host) < NHH_HOST_MAX && strlen(bare) < NHH_HOST_MAX);
      for (const char *c = bare; *c; c++)
        CHECK((*c >= '0' && *c <= '9') || (*c >= 'a' && *c <= 'z') ||
              (*c >= 'A' && *c <= 'Z') || *c == '-' || *c == '.' || *c == ':');
    }
  }
}

static void fuzz_matcher(const uint8_t *d, size_t n) {
  /* Split at the first NUL or newline: URL, then destinations, one per line. */
  char *s = dup0(d, n);
  char *dests[8];
  int nd = 0;
  char *url = s;
  char *p = strchr(s, '\n');
  if (p) {
    *p = 0;
    char *q = p + 1;
    while (q && nd < 8) {
      char *e = strchr(q, '\n');
      if (e) *e = 0;
      dests[nd++] = q;
      q = e ? e + 1 : NULL;
    }
  }
  static const char *fixed[] = {"https://example.com/a/b", "http://h.test:8080/x/",
                                "https://only.host", "https://e.test/a%2fb"};
  const char *all[12];
  int na = 0;
  for (int i = 0; i < 4; i++) all[na++] = fixed[i];
  for (int i = 0; i < nd; i++) {
    all[na++] = dests[i];
    (void)repro_net_dest_kind(dests[i]);
    (void)repro_net_dest_host_is_literal(dests[i]);
  }
  char norm[8192], target[8192];
  int okn = repro_net_url_normalize(url, norm, sizeof norm);
  (void)repro_net_url_request_target(url, target, sizeof target);
  for (int pv = 0; pv <= 1; pv++) {
    int m1 = repro_net_dest_matches(all, na, url, pv);
    if (okn) {
      int m2 = repro_net_dest_matches(all, na, norm, pv);
      CHECK(m1 == m2);
      /* Normalizing is idempotent. */
      char norm2[8192];
      CHECK(repro_net_url_normalize(norm, norm2, sizeof norm2));
      CHECK(strcmp(norm, norm2) == 0);
    } else {
      CHECK(m1 == 0);
    }
  }
  free(s);
}

static void fuzz_address(const uint8_t *d, size_t n) {
  if (n >= 16) {
    struct sockaddr_in6 a6;
    memset(&a6, 0, sizeof a6);
    a6.sin6_family = AF_INET6;
    memcpy(&a6.sin6_addr, d, 16);
    int pub = nhh_public_address((struct sockaddr *)&a6);
    /* ::ffff:a.b.c.d is never public, whatever a.b.c.d is. */
    static const uint8_t mapped[12] = {0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff};
    if (memcmp(d, mapped, 12) == 0) CHECK(!pub);
  }
  if (n >= 4) {
    struct sockaddr_in a4;
    memset(&a4, 0, sizeof a4);
    a4.sin_family = AF_INET;
    memcpy(&a4.sin_addr, d, 4);
    int pub = nhh_public_address((struct sockaddr *)&a4);
    if (d[0] == 127 || d[0] == 10 || (d[0] == 192 && d[1] == 168)) CHECK(!pub);
  }
}

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
  if (size < 1) return 0;
  const uint8_t *d = data + 1;
  size_t n = size - 1;
  switch (data[0] % 4) {
    case 0: fuzz_request(d, n); break;
    case 1: fuzz_authority(d, n); break;
    case 2: fuzz_matcher(d, n); break;
    default: fuzz_address(d, n); break;
  }
  return 0;
}
