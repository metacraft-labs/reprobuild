## ``diagnostic(id, message)`` builds the structured record that early
## repository checks and app entry points report. The record is what it was
## built from: the same id and the same message, verbatim, held by value.

import std/unittest

import ../src/repro_diagnostics

suite "repro_diagnostics: diagnostic(id, message)":

  test "the diagnostic carries the id and the message it was given":
    let d = diagnostic("RB0001", "the workspace lock file is missing")
    check d.id == "RB0001"
    check d.message == "the workspace lock file is missing"

  test "id and message are kept verbatim: case, whitespace and newlines included":
    let id = " Repo.Lock-Missing\t"
    let message = "  first line\n  second line\n"
    let d = diagnostic(id, message)
    check d.id == id
    check d.message == message
    check d.id.len == id.len
    check d.message.len == message.len

  test "an empty id and an empty message stay empty":
    let d = diagnostic("", "")
    check d.id == ""
    check d.message == ""

  test "the constructor agrees with the public object literal":
    let built: Diagnostic = diagnostic("RB0002", "entry point refused")
    check built == Diagnostic(id: "RB0002", message: "entry point refused")

  test "a diagnostic is a value: equal inputs give equal diagnostics":
    check diagnostic("RB0003", "same") == diagnostic("RB0003", "same")
    check diagnostic("RB0003", "same") != diagnostic("RB0003", "other")
    check diagnostic("RB0003", "same") != diagnostic("RB0004", "same")

  test "a diagnostic is a value: changing a copy leaves the original alone":
    let original = diagnostic("RB0005", "original message")
    var copy = original
    copy.id = "RB9999"
    copy.message = "changed"
    check original.id == "RB0005"
    check original.message == "original message"
