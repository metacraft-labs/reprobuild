/*
 * One of two translation units that each define a `static` function named
 * `hcr_wire_ref_helper` (see hcr_wire_ref_beta.c). The gate
 * `t_e2e_hcr_linux_wire_request_names_static_target_by_translation_unit`
 * copies this file into its work directory, builds the target from that copy,
 * then rewrites `11` to `77` in the copy and recompiles it as the patch, so the
 * patch object's `STT_FILE` is the target's own.
 *
 * The volatile pointer keeps the helper out of line and its address taken, so
 * it gets a sled and a `.symtab` entry, and the call is real after the patch.
 */
__attribute__((noinline)) static int hcr_wire_ref_helper(void) { return 11; }

static int (*volatile hcr_wire_ref_alpha_call)(void) = hcr_wire_ref_helper;

int hcr_wire_ref_alpha(void) { return hcr_wire_ref_alpha_call(); }
