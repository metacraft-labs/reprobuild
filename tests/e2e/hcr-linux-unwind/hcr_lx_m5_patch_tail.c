/*
 * A second replacement body for the patched victim, shaped so that the
 * return address of its call lies in the LAST bytes of the compiled function.
 *
 * The call is the body's final act: the value it returns is the callee's, so
 * nothing but the epilogue follows the call. Compiled with a frame pointer
 * (the gate passes `-fno-omit-frame-pointer`) that is
 *
 *     push %rbp; mov %rsp,%rbp; call *%rdi; pop %rbp; ret
 *
 * and the return address is two bytes before the end of the function. An
 * unwinder that walks out of the callee looks up `return address - 1`, so the
 * walk crosses the patched frame only if the registered FDE covers the
 * body's final bytes. The gate measures where the return address really
 * landed and fails, rather than passing vacuously, if a toolchain ever lays
 * the body out differently.
 *
 * `zero_call_used_regs("skip")` keeps a toolchain that hardens by default with
 * `-fzero-call-used-regs` from inserting register-clearing instructions
 * between the call and the `ret`, which would move the return address away
 * from the end. The empty `asm` keeps the call from becoming a tail call, which
 * would leave no patched frame to walk through at all.
 *
 * Like `hcr_lx_m5_patch.c`, the body takes its callee as a parameter so the
 * compiled bytes carry no relocation.
 */

__attribute__((zero_call_used_regs("skip")))
int hcr_lx_m5_patch_tail(int (*reached)(void)) {
  int value = reached();
  __asm__ volatile("" : "+r"(value) : : "memory");
  return value; /* the callee's 77 */
}
