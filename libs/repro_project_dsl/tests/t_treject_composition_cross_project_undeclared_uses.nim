## Project-DSL-Composition M3 item 5, verification entry
## ``treject_composition_cross_project_undeclared_uses``: a
## ``<project>.build.<binding>`` reference compiles only when written in the
## body of a package that names ``<project>`` in its ``uses:``
## (Project-Composition-And-Edge-References.md §"Workspace-graph
## implications").
##
## Before the gate, a consumer that imported the producer's module and
## omitted ``uses: "producer"`` read the binding and compiled: a Nim import is
## all the accessor templates need to be visible, and such a reference
## bypassed the ``uses:`` registry that cycle detection and dependency
## resolution walk. The refusal is a compile error at the reference site
## that names the project and the missing entry.
##
## Cases, each a real producer recipe and a real consumer recipe laid out as
## workspace siblings and compiled by the real ``nim``:
##
## * control -- the consumer declares ``uses: "producer"``, which also
##   imports the producer through the workspace route, and its own binding
##   reading ``producer.build.someEdge`` lifts to a typed module-level
##   storage (so the authorized chain types at module scope as well as in
##   the builder proc);
## * the reproduction -- the consumer imports the producer module directly
##   and declares no ``uses:``;
## * a helper module the consumer imports spells the reference, once as a
##   template (expanded inside a consumer that DOES declare the ``uses:``)
##   and once as a proc that imports the producer itself;
## * two packages in one module, one with the entry and one without: the
##   authorization belongs to the package, not to the module;
## * a local named like the ``uses:`` entry but bound to another package's
##   handle: the match is by spelling, so the authorization must still
##   check that the handle is the entry's own project.
##
## Why out of process: ``package`` cannot expand inside ``compiles``
## (``dsl_port/service_block_compile_probe.nim`` has the measurement), and a
## refusal's message and location are only readable from a real compile.
##
## Test-double policy: NO mocks. Real recipes on a real filesystem, the real
## ``package`` macro, the real compiler.

import std/[unittest]
import ./dsl_port/service_block_compile_probe

const producerRecipe = """
import repro_project_dsl

type ToyHandle* = object
  path*: string

package toyAdapter:
  executable toyEdge:
    cli:
      subcmd "compile":
        flag source is string
        flag binary is string
        outputs result is ToyHandle, binary

package producer:
  build:
    let someEdge = toyAdapter.compile(source = "a.nim", binary = "build/a")

package other:
  build:
    let otherEdge = toyAdapter.compile(source = "b.nim", binary = "build/b")
"""

const refusal =
  "build reference 'producer.build.someEdge' names project 'producer', " &
  "which is not in the `uses:` of the package whose body contains it. " &
  "Add `uses: \"producer\"` to that package."

proc probe(consumer, tag: string;
           siblings: openArray[(string, string)] = []):
    ServiceCompileProbeResult =
  result = checkConsumerWithProducer("producer", producerRecipe, consumer,
    "undeclared-uses-" & tag, siblings)
  checkpoint result.output

suite "treject_composition_cross_project_undeclared_uses":

  test "control: a consumer declaring uses: reads the binding":
    let accepted = probe("""
import repro_project_dsl

package consumer:
  uses:
    "producer"
  build:
    let fromProducer = producer.build.someEdge
    discard fromProducer

static:
  doAssert declared(composeBindingInit_consumer_fromProducer),
    "the consumer's own binding did not lift: its RHS did not type"
""", "control")
    require accepted.ok

  test "a consumer importing the producer without uses: is refused":
    let rejected = probe("""
import repro_project_dsl
import ../producer/repro

package consumer:
  build:
    let fromProducer = producer.build.someEdge
    discard fromProducer
""", "direct-import")
    check not rejected.ok
    check rejected.mentions(refusal)
    # At the reference, line 6 of the consumer.
    check rejected.mentions("consumer/recipe.nim(6, ")

  test "a reference spelled in a helper template is refused":
    # The consumer declares the entry, so the producer is in scope where the
    # template expands; the reference is still not written in its body.
    let rejected = probe("""
import repro_project_dsl
import ./helper

package consumer:
  uses:
    "producer"
  build:
    let fromProducer = edgeOfProducer()
    discard fromProducer
""", "helper-template", [("helper.nim", """
template edgeOfProducer*(): untyped =
  producer.build.someEdge
""")])
    check not rejected.ok
    check rejected.mentions(refusal)
    check rejected.mentions("consumer/helper.nim(2, ")

  test "a reference spelled in a helper proc is refused":
    let rejected = probe("""
import repro_project_dsl
import ./helper

package consumer:
  build:
    let fromProducer = edgeOfProducer()
    discard fromProducer
""", "helper-proc", [("helper.nim", """
import repro_project_dsl
import ../producer/repro

proc edgeOfProducer*(): auto =
  producer.build.someEdge
""")])
    check not rejected.ok
    check rejected.mentions(refusal)
    check rejected.mentions("consumer/helper.nim(5, ")

  test "the entry authorizes its own package, not the module":
    let rejected = probe("""
import repro_project_dsl

package declares:
  uses:
    "producer"
  build:
    let fromProducer = producer.build.someEdge
    discard fromProducer

package omits:
  build:
    let fromProducer = producer.build.someEdge
    discard fromProducer
""", "per-package")
    check not rejected.ok
    check rejected.mentions(refusal)
    # Only `omits` (line 12) is refused; `declares` (line 7) is not.
    check rejected.mentions("consumer/recipe.nim(12, ")
    check not rejected.mentions("consumer/recipe.nim(7, ")

  test "a local spelling a uses: entry does not authorize another project":
    # `producer` is declared, `other` is not. Shadowing the name `producer`
    # with `other`'s const must not let `other`'s binding through: the
    # refusal names `other`, the project actually read.
    let rejected = probe("""
import repro_project_dsl

package consumer:
  uses:
    "producer"
  build:
    let producer = other
    let fromOther = producer.build.otherEdge
    discard fromOther
""", "shadowed-alias")
    check not rejected.ok
    check rejected.mentions(
      "build reference 'other.build.otherEdge' names project 'other'")
    check rejected.mentions("Add `uses: \"other\"` to that package.")
    check rejected.mentions("consumer/recipe.nim(8, ")
