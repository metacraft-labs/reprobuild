## Edge behaviour of the evidence record (`evidence_record.nim`) and of the
## peer-cache Prometheus exposition (`metrics.nim`).
##
## EVIDENCE:
##   * `redact` is an ALLOW-LIST: a field whose name is not in
##     `EvidenceFieldAllowList` (an environment, a source body) is dropped,
##     an allow-listed one is kept;
##   * payload bytes survive only for triggers in `PayloadCaptureTriggers`
##     (protocol metadata, e.g. `frame-refused`); any other trigger (a
##     `blob-digest-mismatch`, whose payload may be a source file) keeps only
##     the payload's digest and size;
##   * a captured payload over `MaxCapturedPayloadBytes` is truncated to
##     exactly that many bytes, so the redacted record still encodes into
##     something the sink decodes;
##   * `decodeEvidenceRecord` is strict: trailing bytes after a record are
##     refused; every category, `heartbeat` included, round-trips.
##
## METRICS:
##   * histogram buckets are INCLUSIVE upper bounds: a latency exactly on a
##     bucket's cap lands in that bucket;
##   * the `+Inf` bucket counts every observation (it equals `_count`), the
##     ones above the last finite cap included;
##   * `_sum` is the latency sum in seconds, not the observation count;
##   * `repro_peer_cache_pool_conns_idle` renders the idle count and
##     `..._pool_conns_active` the active one.
##
## MOCK POLICY — none: pure functions over in-memory values.

import std/[strutils, unittest]

import repro_peer_cache

proc sampleValue(text, prefix: string): string =
  ## The value of the first exposition line that starts with `prefix`
  ## (`<name>{labels} <value>`), or "" when there is none.
  for line in text.splitLines():
    if line.startsWith(prefix):
      return line[prefix.len .. ^1].strip()
  ""

proc bucketLine(le: string): string =
  "repro_peer_cache_fetch_latency_seconds_bucket{le=\"" & le & "\"}"

proc bytesOf(n: int; seed: int): seq[byte] =
  result = newSeq[byte](n)
  for i in 0 ..< n:
    result[i] = byte((i * 31 + seed) and 0xff)

suite "evidence record redaction and strict decode edges":

  test "redact drops a field whose name is not allow-listed and keeps an allow-listed one":
    let rec = newEvidenceRecord(ecDetection, "peer-cache-content",
      "blob-digest-mismatch",
      [("peer", "p1"), ("env", "AWS_SECRET_ACCESS_KEY=hunter2"),
       ("source", "int main() { return 0; }"), ("digest", "abc")])
    let redacted = redact(rec)
    check redacted.field("peer") == "p1"
    check redacted.field("digest") == "abc"
    check redacted.field("env") == ""
    check redacted.field("source") == ""
    check redacted.fields.len == 2
    for f in redacted.fields:
      check f[0] in EvidenceFieldAllowList
    # The line a trusted node's local log stores carries neither.
    let line = localLogEntry(rec)
    check "hunter2" notin line
    check "int main" notin line

  test "redact keeps no payload byte for a blob-digest-mismatch, only its digest and size":
    let payload = bytesOf(1_000, 7)
    let rec = newEvidenceRecord(ecDetection, "peer-cache-content",
      "blob-digest-mismatch", [("peer", "p1")], payload = payload)
    let redacted = redact(rec)
    check redacted.payload.len == 0
    check redacted.payloadSize == 1_000'u64
    check redacted.payloadDigest == rec.payloadDigest
    check redacted.payloadDigest == digestOf(payload)

  test "redact keeps the payload of a frame-refused trigger, which is protocol metadata":
    check "frame-refused" in PayloadCaptureTriggers
    let payload = bytesOf(512, 3)
    let rec = newEvidenceRecord(ecDetection, "boundary-gate", "frame-refused",
      [("peer", "p1")], payload = payload)
    let redacted = redact(rec)
    check redacted.payload == payload
    check redacted.payloadSize == 512'u64

  test "a captured payload over the cap is truncated to MaxCapturedPayloadBytes and still decodes":
    let observed = bytesOf(MaxCapturedPayloadBytes + 1_000, 11)
    let rec = newEvidenceRecord(ecDetection, "peer-cache-memo",
      "memo-issuer-unbound", [("peer", "p2")], payload = observed)
    let redacted = redact(rec)
    check redacted.payload.len == MaxCapturedPayloadBytes
    check redacted.payload == observed[0 ..< MaxCapturedPayloadBytes]
    # Size and digest still describe the payload AS OBSERVED.
    check redacted.payloadSize == uint64(observed.len)
    check redacted.payloadDigest == digestOf(observed)
    # The sink can decode what the worker sends.
    let back = decodeEvidenceRecord(encodeEvidenceRecord(redacted))
    check back.payload.len == MaxCapturedPayloadBytes
    check back.payloadSize == uint64(observed.len)

  test "decodeEvidenceRecord refuses trailing bytes after a record":
    let rec = redact(newEvidenceRecord(ecAudit, "boundary-gate", "blob-fetch",
      [("peer", "p3"), ("size", "12")], nowMs = 1_234, pid = 42))
    let encoded = encodeEvidenceRecord(rec)
    # Control: the exact encoding decodes.
    let back = decodeEvidenceRecord(encoded)
    check back.field("peer") == "p3"
    check back.senderTimeMs == 1_234'i64
    var trailing = encoded
    trailing.add(0'u8)
    expect EvidenceRecordError:
      discard decodeEvidenceRecord(trailing)

  test "a heartbeat-category evidence record round-trips through the codec":
    let rec = newEvidenceRecord(ecHeartbeat, "peer-cache-content", "",
      [("intervalMs", "5000")], nowMs = 99)
    let back = decodeEvidenceRecord(encodeEvidenceRecord(rec))
    check back.category == ecHeartbeat
    check back.detector == "peer-cache-content"
    check back.field("intervalMs") == "5000"
    # The other categories too, so every declared category is accepted.
    for cat in [ecAudit, ecDetection]:
      let other = newEvidenceRecord(cat, "boundary-gate", "x")
      check decodeEvidenceRecord(encodeEvidenceRecord(other)).category == cat

suite "peer-cache Prometheus histogram and gauge edges":

  test "a latency exactly on a bucket bound lands in that bucket":
    let m = newPeerCacheMetrics()
    recordFetchLatency(m, 250)
    let text = renderPrometheus(m)
    check sampleValue(text, bucketLine("0.100")) == "0"
    check sampleValue(text, bucketLine("0.250")) == "1"
    check sampleValue(text, bucketLine("0.500")) == "1"
    # Every finite bound, one observation each, exactly on it: the
    # cumulative count at bound i is i + 1.
    let all = newPeerCacheMetrics()
    for i in 0 .. 6:
      recordFetchLatency(all, FetchLatencyBucketsMs[i])
    for i in 0 .. 6:
      check all.fetchLatencyBuckets[i] == 1'u64
    let allText = renderPrometheus(all)
    check sampleValue(allText, bucketLine("0.001")) == "1"
    check sampleValue(allText, bucketLine("0.005")) == "2"
    check sampleValue(allText, bucketLine("0.025")) == "3"
    check sampleValue(allText, bucketLine("0.100")) == "4"
    check sampleValue(allText, bucketLine("0.250")) == "5"
    check sampleValue(allText, bucketLine("0.500")) == "6"
    check sampleValue(allText, bucketLine("1.000")) == "7"

  test "the +Inf bucket counts observations above the last finite cap and equals _count":
    let m = newPeerCacheMetrics()
    recordFetchLatency(m, 4)
    recordFetchLatency(m, 9_999)
    recordFetchLatency(m, 1_001)
    let text = renderPrometheus(m)
    check sampleValue(text, bucketLine("1.000")) == "1"
    check sampleValue(text, bucketLine("+Inf")) == "3"
    check sampleValue(text,
      "repro_peer_cache_fetch_latency_seconds_count") == "3"

  test "the _sum line is the latency sum in seconds":
    let m = newPeerCacheMetrics()
    recordFetchLatency(m, 250)
    recordFetchLatency(m, 1_500)
    let text = renderPrometheus(m)
    check sampleValue(text, "repro_peer_cache_fetch_latency_seconds_sum") ==
      "1.750"
    check sampleValue(text,
      "repro_peer_cache_fetch_latency_seconds_count") == "2"

  test "pool_conns_idle renders the idle count and pool_conns_active the active count":
    let m = newPeerCacheMetrics()
    setPoolGauges(m, 5, 2)
    check m.poolConnsActive == 5
    check m.poolConnsIdle == 2
    let text = renderPrometheus(m)
    check sampleValue(text, "repro_peer_cache_pool_conns_idle ") == "2"
    check sampleValue(text, "repro_peer_cache_pool_conns_active ") == "5"
