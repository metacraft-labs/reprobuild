/* net_http_head.h -- see net_http_head.c. */
#ifndef REPRO_NET_HTTP_HEAD_H
#define REPRO_NET_HTTP_HEAD_H
#include <stddef.h>
#include <sys/socket.h>

#define NHH_MAX_HEADERS 100
#define NHH_HOST_MAX 256

/* Outcome of nhh_parse_request. */
enum {
  NHH_OK = 0,
  NHH_BAD = 400,          /* not a request the proxy will read */
  NHH_LENGTH = 411        /* a body it cannot frame: Transfer-Encoding */
};

struct nhh_header {
  const char *name;       /* NUL-terminated, inside the parsed buffer */
  const char *value;      /* NUL-terminated, OWS trimmed */
};

struct nhh_request {
  const char *method;     /* a token */
  const char *target;     /* request-target, as written */
  const char *version;    /* "HTTP/1.0" or "HTTP/1.1" */
  int n_headers;
  struct nhh_header headers[NHH_MAX_HEADERS];
  long long content_length;   /* -1 when absent */
  const char *why;        /* for a refusal: what was wrong */
};

/* Parse the request head in buf[0 .. len), which ends with CRLF CRLF.
   Modifies buf (NUL-terminates fields). Returns NHH_OK or the status of the
   refusal, with r->why set. */
int nhh_parse_request(char *buf, size_t len, struct nhh_request *r);

/* Parse "<host>[:<port>]" (len bytes). host keeps IPv6 brackets; bare is the
   host as dialled. default_port 0 makes the port mandatory. Returns 1 on
   success. host and bare must hold NHH_HOST_MAX bytes. */
int nhh_parse_authority(const char *auth, size_t len, int default_port,
                        char *host, char *bare, unsigned *port);

/* Write the forwarded head: "<method> <target> <version>\r\nHost: <authority>\r\n",
   then each allowlisted header as "name: value\r\n", then
   "Connection: close\r\n\r\n". Returns the length written, or -1 when it
   does not fit in cap. */
int nhh_emit_request(const struct nhh_request *r, const char *target,
                     const char *authority, char *out, size_t cap);

/* 1 when the address may be dialled from the host: not in any non-public
   range (Sandbox-And-Monitoring.md SRE-M2, SEC-865). */
int nhh_public_address(const struct sockaddr *sa);
#endif
