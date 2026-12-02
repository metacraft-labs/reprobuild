/*
 * Target process for
 * `t_e2e_hcr_linux_wire_request_names_static_target_by_translation_unit`.
 *
 * It calls both same-named `static` helpers (through their translation units'
 * global accessors) and the global decoy, lets the production C agent serve
 * one connection, then calls all three again and prints the six values. The
 * decoy is what a bare-name retry of `changedFunctions[0]` would patch, so a
 * qualified miss that fell back to it shows up as a changed decoy value.
 *
 * The registered symbol table deliberately names neither helper: the gate is
 * about the ELF resolver the agent reaches over the wire.
 */
#include <stdio.h>

#include "repro_hcr_agent.h"

int hcr_wire_ref_alpha(void);
int hcr_wire_ref_beta(void);

__attribute__((noinline, used)) int hcr_wire_ref_decoy(void) { return 33; }

static int (*volatile hcr_wire_ref_decoy_call)(void) = hcr_wire_ref_decoy;

int main(void) {
  repro_hcr_agent_symbol symbols[1];
  int alpha_before = hcr_wire_ref_alpha();
  int beta_before = hcr_wire_ref_beta();
  int decoy_before = hcr_wire_ref_decoy_call();
  int start_rc;
  int poll_rc;

  symbols[0].name = "hcr_wire_ref_unrelated_registration";
  symbols[0].address = (void *)hcr_wire_ref_decoy;
  start_rc = repro_hcr_agent_start_polling_from_env(
      repro_hcr_agent_default_support_profile(), symbols, 1);
  poll_rc = repro_hcr_agent_poll();

  printf("{\"alphaBefore\":%d,\"betaBefore\":%d,\"decoyBefore\":%d,"
         "\"alphaAfter\":%d,\"betaAfter\":%d,\"decoyAfter\":%d,"
         "\"startRc\":%d,\"pollRc\":%d}\n",
         alpha_before, beta_before, decoy_before, hcr_wire_ref_alpha(),
         hcr_wire_ref_beta(), hcr_wire_ref_decoy_call(), start_rc, poll_rc);
  fflush(stdout);
  return 0;
}
