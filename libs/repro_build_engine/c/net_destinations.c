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
 *     and "/a/b/c", never "/a/bc"); for a path-restricted destination (any
 *     path but "" or "/"), the requested path past the prefix holds no
 *     "%2F", "%5C", "%25", ";", encoded control character or encoded byte
 *     of 0x80 and above, no segment there is one that a server may trim or cut
 *     to "." or ".." ("..%20", "+..", `nd_hidden_dot_segment`), and the same
 *     holds for a segment that normalization drops.
 * Both paths are normalized before comparison (RFC 3986 section 6.2.2,
 * https://www.rfc-editor.org/rfc/rfc3986#section-6.2.2): a percent-encoded
 * unreserved character is decoded (so "%2E%2E" is ".."), the hex digits of
 * the remaining percent-encodings are upper-cased, and "." and ".." segments
 * are removed (section 5.2.4). A backslash, which servers may read as a
 * separator, a raw non-ASCII byte, and encoded bytes of 0x80 and above that
 * are not shortest-form UTF-8 (an overlong %C0%AF reads as '/' to a lenient
 * decoder) make the URL unparsable. A forwarding proxy sends the normalized
 * path on (repro_net_url_request_target), never the raw one, so what the
 * server is sent is what was matched.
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
  char path[ND_PATH_MAX];    /* normalized */
  char raw[ND_PATH_MAX];     /* as written, up to the query */
};

static char nd_lower(char c) { return (c >= 'A' && c <= 'Z') ? (char)(c - 'A' + 'a') : c; }
static char nd_upper(char c) { return (c >= 'a' && c <= 'z') ? (char)(c - 'a' + 'A') : c; }
static int nd_is_hex(char c) {
  return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F');
}
/* The byte that two hex digits encode. */
static int nd_byte(char hi, char lo) {
  hi = nd_upper(hi); lo = nd_upper(lo);
  return ((hi <= '9' ? hi - '0' : hi - 'A' + 10) << 4) | (lo <= '9' ? lo - '0' : lo - 'A' + 10);
}
/* RFC 3986 section 2.3. */
static int nd_is_unreserved(int v) {
  return (v >= 'A' && v <= 'Z') || (v >= 'a' && v <= 'z') || (v >= '0' && v <= '9') ||
         v == '-' || v == '.' || v == '_' || v == '~';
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

/* Shortest-form UTF-8 (RFC 3629 section 4,
   https://www.rfc-editor.org/rfc/rfc3629#section-4): the range the next
   byte must fall in, given a lead byte. Returns the count of continuation
   bytes, or -1 for a byte that cannot lead a well-formed sequence (an
   overlong lead C0/C1, a continuation byte, F5..FF). */
static int nd_utf8_lead(unsigned v, unsigned *lo, unsigned *hi) {
  *lo = 0x80; *hi = 0xBF;
  if (v >= 0xC2 && v <= 0xDF) return 1;
  if (v == 0xE0) { *lo = 0xA0; return 2; }
  if ((v >= 0xE1 && v <= 0xEC) || v == 0xEE || v == 0xEF) return 2;
  if (v == 0xED) { *hi = 0x9F; return 2; }
  if (v == 0xF0) { *lo = 0x90; return 3; }
  if (v >= 0xF1 && v <= 0xF3) return 3;
  if (v == 0xF4) { *hi = 0x8F; return 3; }
  return -1;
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
  memcpy(u->raw, p, pl);
  u->raw[pl] = 0;
  if (pl == 0) { u->path[0] = '/'; u->path[1] = 0; }
  else {
    size_t o = 0;
    /* Encoded bytes of 0x80 and above must be shortest-form UTF-8: a
       lenient decoder reads an overlong form such as %C0%AF as '/'. `need`
       continuation bytes are still owed, each in [ulo, uhi]. */
    int need = 0;
    unsigned ulo = 0x80, uhi = 0xBF;
    for (size_t i = 0; i < pl; i++) {
      char c = p[i];
      if (c == '%') {
        if (i + 2 >= pl || !nd_is_hex(p[i + 1]) || !nd_is_hex(p[i + 2])) return 0;
        char hi = nd_upper(p[i + 1]), lo = nd_upper(p[i + 2]);
        int v = nd_byte(hi, lo);
        if (need > 0) {
          if ((unsigned)v < ulo || (unsigned)v > uhi) return 0;
          need--;
          ulo = 0x80; uhi = 0xBF;
        } else if (v >= 0x80) {
          need = nd_utf8_lead((unsigned)v, &ulo, &uhi);
          if (need < 0) return 0;
        }
        if (nd_is_unreserved(v)) {
          u->path[o++] = (char)v;    /* unreserved: decoded */
        } else {
          u->path[o++] = '%';
          u->path[o++] = hi;
          u->path[o++] = lo;
        }
        i += 2;
        continue;
      }
      /* A raw byte: never inside an encoded UTF-8 sequence, and ASCII only
         (a raw non-ASCII byte makes the URL unparsable). */
      if (need > 0) return 0;
      if ((unsigned char)c <= 0x20 || (unsigned char)c >= 0x7f || c == '\\') return 0;
      u->path[o++] = c;
    }
    if (need > 0) return 0;                  /* a sequence cut short */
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

/* May a server read the segment at `s` as "." or ".."? One that decodes it,
   trims blanks from it or cuts it at a special character may, when, after any
   leading blanks, it begins with one or two dots and what follows them is the
   end, a blank or an encoded character other than an unreserved one ("%20..",
   "..+", "..%3Fx", "+..%3Fx"). "+" counts as a blank, since a form decoder
   reads it as one. (A blank as it is makes a URL unparsable, and the other
   encoded white space is a control character, refused everywhere.) A "." or
   ".." and nothing else is not refused: normalization removes it as every
   server does. "%2E" counts as a dot, since a path as written is not
   normalized. */
static int nd_hidden_dot_segment(const char *s) {
  const char *at = s;
  for (;;) {
    if (*at == '+') at++;
    else if (at[0] == '%' && at[1] == '2' && at[2] == '0') at += 3;
    else if (at[0] == '%' && at[1] == '2' && nd_upper(at[2]) == 'B') at += 3;
    else break;
  }
  const char *end = at;
  int dots = 0;
  for (;; dots++) {
    if (*end == '.') end++;
    else if (end[0] == '%' && end[1] == '2' && nd_upper(end[2]) == 'E') end += 3;
    else break;
  }
  if (dots < 1 || dots > 2) return 0;
  if (*end == 0 || *end == '/') return at != s;
  if (*end == '+') return 1;
  if (*end != '%' || !nd_is_hex(end[1]) || !nd_is_hex(end[2])) return 0;
  return !nd_is_unreserved(nd_byte(end[1], end[2]));
}

/* Does `s` hold a sequence a path-restricted grant refuses past its prefix?
   A server may decode %2F and %5C into separators, read ';' as the end of a
   segment's name, decode twice (%25, so %252F is '/'), or fold a decoded
   non-ASCII character to ASCII by Unicode compatibility normalization (NFKC:
   U+FF0F to '/', U+FF0E to '.'), so any encoded byte of 0x80 or above is
   refused too. It may also cut or trim a segment at a control character
   (%00..%1F, %7F), or trim or cut one to a dot segment
   (`nd_hidden_dot_segment`). Hex digits are compared in either case, since a
   path as written is not normalized. `s` starts at a segment's start or at a
   "/". */
static int nd_refused_past_prefix(const char *s) {
  if (nd_hidden_dot_segment(s)) return 1;
  for (; *s; s++) {
    if (*s == '/' && nd_hidden_dot_segment(s + 1)) return 1;
    if (*s == ';') return 1;
    if (*s != '%' || !nd_is_hex(s[1]) || !nd_is_hex(s[2])) continue;
    char hi = nd_upper(s[1]), lo = nd_upper(s[2]);
    if (hi == '2' && (lo == 'F' || lo == '5')) return 1;       /* %2F, %25 */
    if (hi == '5' && lo == 'C') return 1;                       /* %5C */
    if (hi >= '8') return 1;                                    /* %80..%FF */
    if (hi <= '1' || (hi == '7' && lo == 'F')) return 1; /* %00..%1F, %7F */
  }
  return 0;
}

static size_t nd_slashes(const char *s) {
  size_t n = 0;
  for (; *s; s++) if (*s == '/') n++;
  return n;
}

static int nd_path_granted(const char *dpath, const struct nd_url *u) {
  size_t dl = strlen(dpath);
  if (dl == 0 || (dl == 1 && dpath[0] == '/')) return 1;
  const char *upath = u->path;
  if (strncmp(upath, dpath, dl) != 0) return 0;
  if (dpath[dl - 1] != '/' && upath[dl] != 0 && upath[dl] != '/') return 0;
  /* The granted prefix itself may hold a refused sequence (an API that
     encodes a slash inside one segment's name). */
  if (nd_refused_past_prefix(upath + dl)) return 0;
  /* The path as the request wrote it holds the same sequences, except in a
     segment that normalization dropped: a server that decodes first reads
     "/a/b/x%2F/../c" and "/a/..%2Fz/../b/c" otherwise. A dropped segment may
     stand before the prefix ends, so all of the written path counts then.
     This also refuses a request with dot segments under a destination that
     itself holds such a sequence; without dot segments it is granted. */
  if (nd_slashes(u->raw) > nd_slashes(upath) && nd_refused_past_prefix(u->raw)) return 0;
  return 1;
}

int repro_net_dest_matches(const char *const *dests, int n, const char *url,
                           int path_visible) {
  struct nd_url u;
  if (!url || !nd_parse(url, 0, &u)) return 0;
  for (int i = 0; i < n; i++) {
    struct nd_url d;
    if (!dests[i] || !nd_parse(dests[i], 1, &d)) continue;
    if (d.https != u.https || d.port != u.port || strcmp(d.host, u.host) != 0) continue;
    if (!path_visible || nd_path_granted(d.path, &u)) return 1;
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
