/*
 * net_destinations.c -- the tracked-destination rule of a `netFetch` action.
 *
 * Sandbox-And-Monitoring.md, "Run-time `netFetch` destinations as evidence
 * (SRE-M2)". One implementation, shared by the engine's own fetchers (through
 * net_destinations.nim) and by the network supervisor's egress proxy
 * (net_egress_proxy_linux.c), so the two can never disagree about what a
 * destination grants. Plain C with no allocation and no platform calls: it is
 * compiled on every platform.
 *
 * A tracked destination is one of:
 *   - a NETWORK destination: an absolute http or https URL with no user
 *     information, query or fragment; matched here;
 *   - a LOCAL destination: an absolute path or a file:// URL (a mirror on
 *     this host's filesystem); never matched here;
 *   - a DELEGATED destination: nix://... or scoop://... (a foreign
 *     provisioner whose own policy governs its fetches); never matched here.
 *
 * Matching (a requested URL against a network destination):
 *   - schemes equal (compared in lower case);
 *   - hosts equal, in ASCII lower case, a trailing dot removed, an IPv6
 *     literal in brackets; no wildcards;
 *   - ports equal, the scheme's default (80, 443) when none is written;
 *   - the destination's path is a prefix at a segment boundary: "" or "/"
 *     grants every path, a path ending in "/" grants the paths under it, any
 *     other path grants itself and the paths under it ("/a/b" grants "/a/b"
 *     and "/a/b/c", never "/a/bc").
 * Both paths are normalized before comparison (RFC 3986 section 6.2.2,
 * https://www.rfc-editor.org/rfc/rfc3986#section-6.2.2): a percent-encoded
 * unreserved character is decoded (so "%2E%2E" is ".."), the hex digits of
 * the remaining percent-encodings are upper-cased, and "." and ".." segments
 * are removed (section 5.2.4). A backslash, which servers may read as a
 * separator, makes the URL unparsable. A forwarding proxy sends the
 * normalized path on (repro_net_url_request_target), never the raw one, so
 * what the server resolves is what was matched.
 * A requested URL's query and fragment are not part of the match.
 *
 * When the path is not visible (a CONNECT tunnel), the match is on scheme,
 * host and port only.
 */
#include <stddef.h>
#include <string.h>

#include "net_destinations.h"

#define ND_HOST_MAX 256
#define ND_PATH_MAX 4096

struct nd_url {
  int https;                 /* 1 https, 0 http */
  char host[ND_HOST_MAX];
  unsigned port;
  char path[ND_PATH_MAX];
};

static char nd_lower(char c) { return (c >= 'A' && c <= 'Z') ? (char)(c - 'A' + 'a') : c; }
static char nd_upper(char c) { return (c >= 'a' && c <= 'z') ? (char)(c - 'a' + 'A') : c; }
static int nd_is_hex(char c) {
  return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F');
}

static int nd_prefix_ci(const char *s, const char *prefix) {
  for (; *prefix; s++, prefix++)
    if (nd_lower(*s) != *prefix) return 0;
  return 1;
}

/* Remove dot segments in place (RFC 3986 5.2.4) from an absolute path. */
static void nd_remove_dot_segments(char *path) {
  char out[ND_PATH_MAX];
  size_t o = 0;
  const char *in = path;
  while (*in) {
    if (strncmp(in, "../", 3) == 0) { in += 3; continue; }
    if (strncmp(in, "./", 2) == 0) { in += 2; continue; }
    if (strncmp(in, "/./", 3) == 0) { in += 2; continue; }
    if (strcmp(in, "/.") == 0) { in += 1; ((char *)in)[0] = '/'; continue; }
    if (strncmp(in, "/../", 4) == 0 || strcmp(in, "/..") == 0) {
      if (in[3] == 0) { in += 2; ((char *)in)[0] = '/'; }
      else in += 3;
      while (o > 0 && out[o - 1] != '/') o--;
      if (o > 0) o--;
      continue;
    }
    if (strcmp(in, ".") == 0 || strcmp(in, "..") == 0) break;
    /* Move the first segment (with its leading "/", if any) to the output. */
    if (*in == '/') { if (o + 1 < sizeof out) out[o++] = *in; in++; }
    while (*in && *in != '/') { if (o + 1 < sizeof out) out[o++] = *in; in++; }
  }
  out[o] = 0;
  memcpy(path, out, o + 1);
}

/* A host is a bracketed IPv6 literal (hex digits, ':' and '.'), or labels
   of letters, digits and '-' joined by single dots, with at most one
   trailing dot (SEC-865 fuzzing found a host with a control byte and a
   doubled trailing dot, which normalized differently a second time). */
static int nd_valid_host(const char *h) {
  size_t n = strlen(h);
  if (n == 0) return 0;
  if (h[0] == '[') {
    if (n < 4 || h[n - 1] != ']') return 0;
    for (size_t i = 1; i + 1 < n; i++) {
      char c = h[i];
      if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || c == ':' || c == '.')) return 0;
    }
    return 1;
  }
  size_t label = 0;
  for (size_t i = 0; i < n; i++) {
    char c = h[i];
    if (c == '.') {
      if (label == 0) return 0;          /* an empty label: ".." or a leading dot */
      label = 0;
      continue;
    }
    if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || c == '-')) return 0;
    label++;
  }
  return 1;
}

/* Parse an absolute http(s) URL. `strict` refuses user information, a query
   and a fragment (a destination); otherwise the query and fragment are cut
   off (a requested URL). Returns 1 on success. */
static int nd_parse(const char *s, int strict, struct nd_url *u) {
  memset(u, 0, sizeof *u);
  const char *p;
  if (nd_prefix_ci(s, "https://")) { u->https = 1; p = s + 8; }
  else if (nd_prefix_ci(s, "http://")) { u->https = 0; p = s + 7; }
  else return 0;
  /* Authority: up to "/", "?", "#" or the end. */
  const char *a = p;
  while (*p && *p != '/' && *p != '?' && *p != '#') p++;
  const char *aend = p;
  for (const char *q = a; q < aend; q++)
    if (*q == '@') return 0;  /* user information is never part of a destination */
  const char *hend = aend;
  const char *portp = NULL;
  if (a < aend && *a == '[') {
    const char *rb = memchr(a, ']', (size_t)(aend - a));
    if (!rb) return 0;
    hend = rb + 1;
    if (hend < aend) {
      if (*hend != ':') return 0;
      portp = hend + 1;
    }
  } else {
    for (const char *q = a; q < aend; q++)
      if (*q == ':') { hend = q; portp = q + 1; break; }
  }
  size_t hl = (size_t)(hend - a);
  if (hl == 0 || hl >= ND_HOST_MAX) return 0;
  for (size_t i = 0; i < hl; i++) u->host[i] = nd_lower(a[i]);
  u->host[hl] = 0;
  if (!nd_valid_host(u->host)) return 0;
  /* One trailing dot (a fully qualified name) is not part of the name. */
  if (hl > 1 && u->host[hl - 1] == '.' && u->host[0] != '[') u->host[hl - 1] = 0;
  if (u->host[0] == 0) return 0;
  if (portp) {
    unsigned long port = 0;
    if (portp == aend) return 0;
    for (const char *q = portp; q < aend; q++) {
      if (*q < '0' || *q > '9') return 0;
      port = port * 10 + (unsigned long)(*q - '0');
      if (port > 65535) return 0;
    }
    if (port == 0) return 0;
    u->port = (unsigned)port;
  } else {
    u->port = u->https ? 443 : 80;
  }
  /* Path. */
  const char *pend = p;
  while (*pend && *pend != '?' && *pend != '#') pend++;
  if (strict && *pend) return 0;
  size_t pl = (size_t)(pend - p);
  if (pl + 2 >= ND_PATH_MAX) return 0;
  if (pl == 0) { u->path[0] = '/'; u->path[1] = 0; }
  else {
    size_t o = 0;
    for (size_t i = 0; i < pl; i++) {
      char c = p[i];
      if (c == '%') {
        if (i + 2 >= pl || !nd_is_hex(p[i + 1]) || !nd_is_hex(p[i + 2])) return 0;
        char hi = nd_upper(p[i + 1]), lo = nd_upper(p[i + 2]);
        int v = ((hi <= '9' ? hi - '0' : hi - 'A' + 10) << 4) | (lo <= '9' ? lo - '0' : lo - 'A' + 10);
        if ((v >= 'A' && v <= 'Z') || (v >= 'a' && v <= 'z') || (v >= '0' && v <= '9') ||
            v == '-' || v == '.' || v == '_' || v == '~') {
          u->path[o++] = (char)v;    /* unreserved: decoded */
        } else {
          u->path[o++] = '%';
          u->path[o++] = hi;
          u->path[o++] = lo;
        }
        i += 2;
        continue;
      }
      if ((unsigned char)c <= 0x20 || (unsigned char)c >= 0x7f || c == '\\') return 0;
      u->path[o++] = c;
    }
    u->path[o] = 0;
    nd_remove_dot_segments(u->path);
    if (u->path[0] != '/') {
      memmove(u->path + 1, u->path, strlen(u->path) + 1);
      u->path[0] = '/';
    }
  }
  return 1;
}

int repro_net_dest_kind(const char *dest) {
  if (!dest || !*dest) return ND_INVALID;
  if (dest[0] == '/') return ND_LOCAL;
  if (nd_prefix_ci(dest, "file://")) return ND_LOCAL;
  /* A Windows drive path (C:\... or C:/...) is local too. */
  if (((dest[0] >= 'A' && dest[0] <= 'Z') || (dest[0] >= 'a' && dest[0] <= 'z')) &&
      dest[1] == ':' && (dest[2] == '\\' || dest[2] == '/'))
    return ND_LOCAL;
  if (nd_prefix_ci(dest, "nix://") || nd_prefix_ci(dest, "scoop://")) return ND_DELEGATED;
  struct nd_url u;
  if (nd_parse(dest, 1, &u)) return ND_NETWORK;
  return ND_INVALID;
}

static int nd_path_granted(const char *dpath, const char *upath) {
  size_t dl = strlen(dpath);
  if (dl == 0 || (dl == 1 && dpath[0] == '/')) return 1;
  if (strncmp(upath, dpath, dl) != 0) return 0;
  if (dpath[dl - 1] == '/') return 1;
  return upath[dl] == 0 || upath[dl] == '/';
}

int repro_net_dest_matches(const char *const *dests, int n, const char *url,
                           int path_visible) {
  struct nd_url u;
  if (!url || !nd_parse(url, 0, &u)) return 0;
  for (int i = 0; i < n; i++) {
    struct nd_url d;
    if (!dests[i] || !nd_parse(dests[i], 1, &d)) continue;
    if (d.https != u.https || d.port != u.port || strcmp(d.host, u.host) != 0) continue;
    if (!path_visible || nd_path_granted(d.path, u.path)) return 1;
  }
  return 0;
}

int repro_net_url_normalize(const char *url, char *out, size_t cap) {
  struct nd_url u;
  if (!url || !out || cap == 0 || !nd_parse(url, 0, &u)) return 0;
  int defport = u.https ? 443 : 80;
  size_t need = strlen(u.host) + strlen(u.path) + 16;
  if (need >= cap) return 0;
  char portbuf[8] = "";
  if ((int)u.port != defport) {
    /* ":<port>" */
    char tmp[8]; int k = 0; unsigned p = u.port;
    do { tmp[k++] = (char)('0' + p % 10); p /= 10; } while (p);
    portbuf[0] = ':';
    for (int i = 0; i < k; i++) portbuf[1 + i] = tmp[k - 1 - i];
    portbuf[1 + k] = 0;
  }
  strcpy(out, u.https ? "https://" : "http://");
  strcat(out, u.host);
  strcat(out, portbuf);
  strcat(out, u.path);
  return 1;
}

int repro_net_url_request_target(const char *url, char *out, size_t cap) {
  struct nd_url u;
  if (!url || !out || cap == 0 || !nd_parse(url, 0, &u)) return 0;
  /* The query, as written, after the normalized path; never the fragment. */
  const char *q = strchr(url, '?');
  const char *f = strchr(url, '#');
  if (q && f && f < q) q = NULL;
  size_t ql = 0;
  if (q) ql = f && f > q ? (size_t)(f - q) : strlen(q);
  for (size_t i = 0; i < ql; i++) {
    unsigned char c = (unsigned char)q[i];
    if (c <= 0x20 || c >= 0x7f) return 0;
  }
  size_t pl = strlen(u.path);
  if (pl + ql + 1 > cap) return 0;
  memcpy(out, u.path, pl);
  memcpy(out + pl, q ? q : "", ql);
  out[pl + ql] = 0;
  return 1;
}

int repro_net_dest_host_is_literal(const char *dest) {
  struct nd_url u;
  if (!dest || !nd_parse(dest, 1, &u)) return 0;
  if (u.host[0] == '[') return 1;                  /* an IPv6 literal */
  /* Digits, dots and hex forms ("10.0.0.1", "2130706433", "0x7f.1", "127.1")
     are numeric to the resolver (inet_aton): treat any host made only of
     digits, dots and an "0x" prefix per part as a literal. A name always has
     a letter outside such a prefix. */
  int letter = 0;
  for (const char *c = u.host; *c; c++) {
    if (*c >= '0' && *c <= '9') continue;
    if (*c == '.') continue;
    if ((*c == 'x') && c > u.host && c[-1] == '0' && (c - 1 == u.host || c[-2] == '.')) continue;
    if (((*c >= 'a' && *c <= 'f')) ) {
      /* a hex digit counts only inside an 0x part */
      const char *b = c;
      while (b > u.host && b[-1] != '.') b--;
      if (b[0] == '0' && b[1] == 'x') continue;
    }
    letter = 1;
    break;
  }
  return !letter;
}
