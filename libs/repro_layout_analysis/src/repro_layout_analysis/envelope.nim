## repro_layout_analysis/envelope — the one answer shape of every layout tool.
##
## ``spec/Build-Layout-Analysis-And-Search.md`` § Output contract. Every tool
## of that specification (T1 to T11) answers in this envelope, as JSON
## (``--format=json``) or as a table. BLO-M2 and BLO-M3 both implement it
## here, exactly as specified, so there is one copy.
##
## The rules it encodes:
##
## * ``status`` is ``ok``, ``partial`` (some inputs missing, listed in
##   ``gaps``), ``no-data`` (the instrument works and nothing matched) or
##   ``instrument-missing`` (the data source is absent or unreachable). Exit
##   codes follow RunQuota's: 0, 0, 3 and 4 (``exitCodeFor``).
## * Every estimated number is ``{"p50", "lo", "hi", "n", "basis"}``
##   (``Estimate``); a number read directly from an artifact or a row
##   carries only its ``basis`` (``measuredJson``).
## * ``findings`` use the Finding Format of Build-Analytics, each with the
##   ``repro.nim`` change it suggests, as text for the user to make.
## * Missing data is never zero: an absent value is JSON ``null`` and the
##   reason is a ``gaps`` entry.
## * Outputs are deterministic for the same inputs: no clock, no host name,
##   no random order. Two runs over the same tree diff to nothing.
##
## Pure: no file system, no process, no clock.

import std/[algorithm, json, math, strutils]

const
  EnvelopeSchema* = 1
    ## ``schema`` of every envelope this module writes.

type
  EnvelopeStatus* = enum
    esOk = "ok"
    esPartial = "partial"
    esNoData = "no-data"
    esInstrumentMissing = "instrument-missing"

  Basis* = enum
    ## Where a number comes from.
    bObserved = "observed"   ## measured on a recorded execution
    bModelled = "modelled"   ## computed from a model over recorded data
    bArtifact = "artifact"   ## read from an artifact or a row as is

  Estimate* = object
    ## An estimated number with its uncertainty. ``n`` is the number of
    ## samples the interval rests on (commits, rows, bootstrap draws' basis).
    p50*, lo*, hi*: float
    n*: int
    basis*: Basis

  EnvelopeScope* = object
    repo*: string
    workspace*: bool
    profile*: string
    hardwareProfile*: string

  MeasuredAgainst* = object
    commit*: string
    dirty*: bool

  HistoryWindow* = object
    ## The history a tool read. ``commits`` = 0 means the tool read none and
    ## the envelope carries ``"window": null``.
    commits*: int
    fromDate*, toDate*: string

  Finding* = object
    ## Build-Analytics § Finding Format, plus the recipe change.
    id*: string
    kind*: string
    confidence*: float
    subjects*: seq[string]
      ## Affected actions, targets or tests (``actions`` in the JSON).
    evidence*: JsonNode
    estimatedImpact*: JsonNode
    caveats*: seq[string]
    next*: seq[string]
    recipeChange*: string
      ## The ``repro.nim`` (or recipe data file) change that realizes the
      ## finding, written for a human or an agent to make. Reprobuild never
      ## makes it (spec D1).

  Envelope* = object
    tool*: string
    status*: EnvelopeStatus
    scope*: EnvelopeScope
    measuredAgainst*: MeasuredAgainst
    window*: HistoryWindow
    gaps*: seq[string]
    rows*: seq[JsonNode]
    findings*: seq[Finding]
    extra*: seq[(string, JsonNode)]
      ## Tool-specific top-level members, after the contract's own, in the
      ## order given (``candidates`` of T10, ``clusters`` of T4, ...).

proc exitCodeFor*(status: EnvelopeStatus): int =
  ## RunQuota's exit codes: ``ok`` and ``partial`` 0, ``no-data`` 3,
  ## ``instrument-missing`` 4.
  case status
  of esOk, esPartial: 0
  of esNoData: 3
  of esInstrumentMissing: 4

proc exact*(value: float; basis = bModelled; n = 1): Estimate =
  ## An estimate whose interval is a point: a deterministic model output.
  Estimate(p50: value, lo: value, hi: value, n: n, basis: basis)

proc quantile*(sorted: openArray[float]; q: float): float =
  ## Linear-interpolated quantile of an ASCENDING sequence; NaN when empty.
  if sorted.len == 0: return NaN
  if sorted.len == 1: return sorted[0]
  let pos = q * float(sorted.len - 1)
  let lo = int(floor(pos))
  let hi = min(lo + 1, sorted.high)
  sorted[lo] + (sorted[hi] - sorted[lo]) * (pos - float(lo))

proc estimateOf*(samples: openArray[float]; basis: Basis;
                 loQ = 0.05; hiQ = 0.95): Estimate =
  ## p50 and the [loQ, hiQ] interval of ``samples`` (e.g. bootstrap means).
  var s = @samples
  s.sort()
  Estimate(p50: quantile(s, 0.5), lo: quantile(s, loQ), hi: quantile(s, hiQ),
    n: s.len, basis: basis)

proc numJson(x: float): JsonNode =
  ## Integral values print as integers so byte counts stay byte counts; a
  ## NaN (no data) prints as null, never as 0.
  if x.isNaN: return newJNull()
  if x == floor(x) and abs(x) < 9.0e15: %int64(x)
  else: %(round(x * 1000.0) / 1000.0)

proc toJson*(e: Estimate): JsonNode =
  %*{"p50": numJson(e.p50), "lo": numJson(e.lo), "hi": numJson(e.hi),
     "n": e.n, "basis": $e.basis}

proc measuredJson*(value: float; basis = bArtifact): JsonNode =
  ## A number read directly from an artifact or a row: it carries only its
  ## basis (no interval).
  %*{"value": numJson(value), "basis": $basis}

proc missingJson*(): JsonNode =
  ## A value the tool could not establish. Never 0: missing is not zero.
  newJNull()

proc toJson*(f: Finding): JsonNode =
  result = %*{"id": f.id, "kind": f.kind,
    "confidence": numJson(f.confidence)}
  var subjects = newJArray()
  for s in f.subjects: subjects.add %s
  result["actions"] = subjects
  result["evidence"] = if f.evidence.isNil: newJObject() else: f.evidence
  result["estimatedImpact"] =
    if f.estimatedImpact.isNil: newJObject() else: f.estimatedImpact
  var caveats = newJArray()
  for c in f.caveats: caveats.add %c
  result["caveats"] = caveats
  var next = newJArray()
  for n in f.next: next.add %n
  result["next"] = next
  result["recipeChange"] = %f.recipeChange

proc toJson*(env: Envelope): JsonNode =
  ## The envelope, members in the contract's order.
  result = newJObject()
  result["tool"] = %env.tool
  result["schema"] = %EnvelopeSchema
  result["status"] = %($env.status)
  result["scope"] = %*{"repo": env.scope.repo,
    "workspace": env.scope.workspace,
    "profile": env.scope.profile,
    "hardware_profile": env.scope.hardwareProfile}
  result["measured_against"] = %*{"commit": env.measuredAgainst.commit,
    "dirty": env.measuredAgainst.dirty}
  result["window"] =
    if env.window.commits > 0:
      %*{"commits": env.window.commits, "from": env.window.fromDate,
         "to": env.window.toDate}
    else: newJNull()
  var gaps = newJArray()
  for g in env.gaps: gaps.add %g
  result["gaps"] = gaps
  var rows = newJArray()
  for r in env.rows: rows.add r
  result["rows"] = rows
  var findings = newJArray()
  for f in env.findings: findings.add toJson(f)
  result["findings"] = findings
  for (key, value) in env.extra:
    result[key] = value

proc settleStatus*(env: var Envelope) =
  ## The status the contents imply, unless the tool already set
  ## ``instrument-missing``: no rows is ``no-data``; rows with gaps is
  ## ``partial``.
  if env.status == esInstrumentMissing: return
  if env.rows.len == 0 and env.findings.len == 0:
    env.status = esNoData
  elif env.gaps.len > 0:
    env.status = esPartial
  else:
    env.status = esOk

# ---------------------------------------------------------------------------
# The readable table (the default on a terminal).
# ---------------------------------------------------------------------------

proc cellText*(node: JsonNode): string =
  ## One table cell: an estimate prints as ``p50 [lo, hi]``, a measured value
  ## as its value, null as ``-`` (missing, not zero).
  if node.isNil or node.kind == JNull: return "-"
  case node.kind
  of JString: node.getStr()
  of JInt: $node.getBiggestInt()
  of JFloat: formatFloat(node.getFloat(), ffDecimal, 3)
  of JBool: $node.getBool()
  of JObject:
    if node.hasKey("p50"):
      let p = cellText(node["p50"])
      let lo = cellText(node{"lo"})
      let hi = cellText(node{"hi"})
      if lo == p and hi == p: p else: p & " [" & lo & ", " & hi & "]"
    elif node.hasKey("value"): cellText(node["value"])
    else: $node
  of JArray:
    var parts: seq[string]
    for item in node: parts.add cellText(item)
    parts.join(",")
  else: $node

proc renderTable*(headers: openArray[string];
                  rows: openArray[seq[string]]): string =
  ## Left-aligned columns, two spaces apart.
  var widths = newSeq[int](headers.len)
  for i, h in headers: widths[i] = h.len
  for row in rows:
    for i in 0 ..< min(row.len, widths.len):
      widths[i] = max(widths[i], row[i].len)
  proc line(cells: openArray[string]): string =
    for i in 0 ..< widths.len:
      let c = if i < cells.len: cells[i] else: ""
      if i == widths.high: result.add c
      else: result.add alignLeft(c, widths[i] + 2)
    result = result.strip(leading = false)
  result.add line(headers) & "\n"
  for row in rows: result.add line(row) & "\n"

proc renderEnvelopeText*(env: Envelope; headers: openArray[string];
                         keys: openArray[string]): string =
  ## The envelope as text: a header naming the tool, status, revision and
  ## window, the gaps, then ``rows`` as a table over ``keys``.
  result = env.tool & ": " & $env.status & " at " &
    (if env.measuredAgainst.commit.len > 0: env.measuredAgainst.commit
     else: "(no commit)") &
    (if env.measuredAgainst.dirty: " (dirty)" else: "")
  if env.window.commits > 0:
    result.add ", " & $env.window.commits & " commits " &
      env.window.fromDate & ".." & env.window.toDate
  result.add "\n"
  for g in env.gaps: result.add "gap: " & g & "\n"
  var cells: seq[seq[string]]
  for row in env.rows:
    var r: seq[string]
    for k in keys: r.add cellText(row{k})
    cells.add r
  if cells.len > 0:
    result.add renderTable(headers, cells)
  for f in env.findings:
    result.add "finding " & f.id & " (" & f.kind & "): " &
      f.subjects.join(", ") & "\n"
    if f.recipeChange.len > 0:
      result.add "  recipe change:\n"
      for l in f.recipeChange.splitLines:
        result.add "    " & l & "\n"
