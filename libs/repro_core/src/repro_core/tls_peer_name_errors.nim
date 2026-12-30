## Says in plain words that a server was refused for its host name.
##
## `tls_peer_name` has OpenSSL compare the name during the handshake, and a
## refusal then reads "certificate verify failed", as for an untrusted or
## expired certificate. A client that asks for a server by its address meets
## this case when the certificate names the server's host name only, so the
## error names the address.
##
## A context that `noteNameRefusals` prepared records, per thread, why the
## last certificate was refused. It decides nothing: OpenSSL's verdict is
## passed on as it is.

when defined(ssl):
  import std/[net, openssl, strutils]

  const
    # https://docs.openssl.org/3.0/man3/X509_STORE_CTX_get_error/
    HostNameMismatch = 62   ## X509_V_ERR_HOSTNAME_MISMATCH
    AddressMismatch = 64    ## X509_V_ERR_IP_ADDRESS_MISMATCH

  var nameRefused {.threadvar.}: bool

  proc X509_STORE_CTX_get_error(ctx: pointer): cint
    {.cdecl, dynlib: DLLUtilName, importc, gcsafe.}

  # `std/openssl` declares the numbers in this one as 64 bits wide.
  proc setVerify(ctx: SslCtx; mode: cint;
                 callback: proc (verdict: cint; store: pointer): cint {.cdecl.})
    {.cdecl, dynlib: DLLSSLName, importc: "SSL_CTX_set_verify", gcsafe.}

  proc noteRefusal(verdict: cint; store: pointer): cint {.cdecl.} =
    if verdict == 0:
      nameRefused = X509_STORE_CTX_get_error(store) in
        [HostNameMismatch.cint, AddressMismatch.cint]
    verdict

  proc noteNameRefusals*(ctx: SslContext) =
    ## ``ctx`` must be one that verifies its peers; it goes on doing so.
    setVerify(ctx.context, SSL_VERIFY_PEER.cint, noteRefusal)

  proc startNoting*() =
    ## Forgets an earlier refusal. For ``explainingNameRefusal``.
    nameRefused = false

  proc explain*(err: ref CatchableError; host: string) =
    ## Puts the noted refusal, if any, in front of the message of ``err``.
    ## For ``explainingNameRefusal``.
    if nameRefused:
      nameRefused = false
      err.msg = "the certificate does not name this " &
        (if isIpAddress(host): "address: " else: "host: ") & host &
        " (" & err.msg.strip() & ")"

  template explainingNameRefusal*(host: string; body: untyped): untyped =
    ## ``body``, which makes the handshake for ``host`` on this thread with a
    ## context from ``noteNameRefusals``. When it fails because the
    ## certificate does not name ``host``, the error says so first; its type
    ## stays the same.
    startNoting()
    try:
      body
    except CatchableError as err:
      explain(err, host)
      raise
else:
  template explainingNameRefusal*(host: string; body: untyped): untyped =
    ## Without TLS there is no certificate to refuse.
    body
