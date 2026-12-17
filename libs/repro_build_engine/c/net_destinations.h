/* net_destinations.h -- see net_destinations.c. */
#ifndef REPRO_NET_DESTINATIONS_H
#define REPRO_NET_DESTINATIONS_H
#include <stddef.h>

enum { ND_INVALID = 0, ND_NETWORK = 1, ND_LOCAL = 2, ND_DELEGATED = 3 };

/* The kind of a tracked destination string. */
int repro_net_dest_kind(const char *dest);
/* 1 when `url` (an absolute http or https URL) is granted by one of the
   network destinations among `dests`; with `path_visible` 0 only scheme,
   host and port are compared (a CONNECT tunnel). */
int repro_net_dest_matches(const char *const *dests, int n, const char *url,
                           int path_visible);
/* The URL as it is matched and recorded: lower-case scheme and host, the
   port only when not the scheme's default, the normalized path, no query
   or fragment. Returns 1 on success. */
int repro_net_url_normalize(const char *url, char *out, size_t cap);
/* The origin-form request target a proxy sends on for `url`: its normalized
   path, then its query as written. Returns 1 on success. */
int repro_net_url_request_target(const char *url, char *out, size_t cap);
/* 1 when the destination's host is an IP-address literal (or a numeric
   spelling the resolver reads as one). */
int repro_net_dest_host_is_literal(const char *dest);
#endif
