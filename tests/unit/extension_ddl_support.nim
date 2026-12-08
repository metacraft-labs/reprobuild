## Reading an extension table's ``create table`` text column by column, for
## the tests that hold Reprobuild's extension ladders to the tables they
## describe.
##
## Extension ladders are data that RunQuota composes into DDL: a product
## declares its table as a list of steps (create the table, add a column,
## create an index) and RunQuota's ``runquota_ladder`` writes the SQL. Two
## texts are read here: the DDL RunQuota
## composes from a ladder, which is what a store runs, and
## the SQL ladders Reprobuild sent before ladders were data, which is what
## every store created before then holds. Both are split into the same
## normalized definitions, so they can be compared item by item. Standard
## library only: the tests compose the DDL themselves with RunQuota's
## ``composeSteps``.

import std/strutils

proc normalizeDefinition(text: string): string =
  ## Whitespace collapsed to single spaces and dropped beside parentheses,
  ## so a hand-wrapped definition and the composer's one-line form compare
  ## equal exactly when they say the same thing.
  var collapsed = ""
  for word in text.splitWhitespace():
    if collapsed.len > 0: collapsed.add(' ')
    collapsed.add(word)
  collapsed.multiReplace([(" (", "("), ("( ", "("), (" )", ")")])

proc tableDefinitions*(createTable: string): seq[string] =
  ## The items of the first ``create table`` statement in ``createTable``
  ## (each column definition and each table constraint), normalized, in
  ## order. Commas inside parentheses (a ``check (... in (...))`` list, a
  ## key's column list) and inside string literals do not split an item.
  let start = createTable.find('(')
  doAssert start >= 0, "no column list in: " & createTable
  var depth = 0
  var inString = false
  var current = ""
  for i in start + 1 ..< createTable.len:
    let c = createTable[i]
    if inString:
      current.add(c)
      if c == '\'': inString = false
      continue
    case c
    of '\'':
      inString = true
      current.add(c)
    of '(':
      inc depth
      current.add(c)
    of ')':
      if depth == 0:
        result.add(normalizeDefinition(current))
        return
      dec depth
      current.add(c)
    of ',':
      if depth == 0:
        result.add(normalizeDefinition(current))
        current = ""
      else:
        current.add(c)
    else:
      current.add(c)
  doAssert false, "unterminated column list in: " & createTable

proc columnDefinitions*(createTable: string): seq[string] =
  ## Only the column definitions: every item that is not a table
  ## constraint.
  for item in tableDefinitions(createTable):
    if not (item.startsWith("primary key") or item.startsWith("foreign key")):
      result.add(item)

proc notNullColumns*(createTable: string): seq[string] =
  ## The columns a ``create table`` marks ``not null``, in order.
  for item in columnDefinitions(createTable):
    if " not null" in item:
      result.add(item.split(' ')[0])
