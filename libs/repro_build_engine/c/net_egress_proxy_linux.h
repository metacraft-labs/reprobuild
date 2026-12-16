/* net_egress_proxy_linux.h -- see net_egress_proxy_linux.c. */
#ifndef REPRO_NET_EGRESS_PROXY_LINUX_H
#define REPRO_NET_EGRESS_PROXY_LINUX_H

/* The loopback port the proxy listens on inside a confined netFetch action's
   network namespace. Fixed, so the action's environment (http_proxy, ...)
   does not vary from run to run; the namespace is new and empty, so nothing
   else holds it. */
#define NEP_PORT 39017

/* Called for every decision, before the client is answered: `reached` 1
   with the normalized URL of a granted request, 0 with what was refused. */
typedef void (*nep_report_fn)(int reached, const char *what);

/* Bind and listen on 127.0.0.1:`port` in the calling process's network
   namespace. Returns the socket, or -1. */
int nep_bind_listener(unsigned port);
/* Serve `listener` on a detached thread. `dests` must outlive the process. */
int nep_start(int listener, const char *const *dests, int n_dests, nep_report_fn report);
/* Once the action has ended: let every connection already made to the proxy
   (accepted, or still in the listen backlog) be decided and reported, for at
   most `timeout_ms`, then shut the listener down. Called by the supervisor
   before it writes the report's `end` line. A no-op when not started. */
void nep_quiesce(int timeout_ms);
#endif
