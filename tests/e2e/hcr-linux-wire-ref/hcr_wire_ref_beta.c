/*
 * The other `static hcr_wire_ref_helper` (see hcr_wire_ref_alpha.c). The gate
 * asserts this one still returns 22 after the alpha helper is patched.
 */
__attribute__((noinline)) static int hcr_wire_ref_helper(void) { return 22; }

static int (*volatile hcr_wire_ref_beta_call)(void) = hcr_wire_ref_helper;

int hcr_wire_ref_beta(void) { return hcr_wire_ref_beta_call(); }
