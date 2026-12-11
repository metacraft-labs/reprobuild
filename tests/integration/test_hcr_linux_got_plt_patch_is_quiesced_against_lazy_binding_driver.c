/*
 * Driver for
 * `tests/integration/t_integration_hcr_linux_got_plt_patch_is_quiesced_against_lazy_binding.nim`.
 *
 * The property under test: on Linux x86_64 the ELF `.got.plt` rewriter
 * (`repro_hcr_patch_elf_got_plt_tx`, which `patchElfGotPlt` and
 * `patchElfGotPltTx` wrap) writes the slot while every other thread of the
 * process is parked by the provider's quiescence handshake, and a lazy binding
 * of the same slot that is in flight when the patch is made can never store
 * the originally resolved address over the patch afterwards. Every write to a
 * dispatch table has to happen inside the window in which the other threads
 * are suspended, so that no thread can observe, or undo, a half-made update.
 *
 * ONE SOURCE, THREE ROLES, selected with -DGOTQ_ROLE:
 *
 *   1  libgotq_callee.so: `gotq_callee`, the function the lazy slot binds to,
 *      and `gotq_replacement`, the patch target. Their results differ
 *      (x + 1 and x + 1000), so every call says which one it reached.
 *   2  libgotq_caller.so: `gotq_call`, whose call to `gotq_callee` goes
 *      through this image's only `.got.plt` slot. Linked `-z lazy`, so the
 *      slot starts unbound and the first call through it runs the dynamic
 *      loader's lazy binder (`_dl_runtime_resolve` -> `_dl_fixup`), which
 *      stores the resolved address into the slot. Linked `-nostartfiles`, so
 *      the image has no `_init`/`_fini` and nothing in it writes its own
 *      writable segment on `dlclose`.
 *   0  the target process (the default).
 *
 * TWO COMPOSITIONS OF THE TARGET, because production compiles
 * `repro_hcr_dispatch_table.c` two ways and both must quiesce:
 *
 *   -DGOTQ_AGENT_COMPOSITION: the Linux provider (through the test probe
 *     shim, which includes the same `repro_hcr_linux_x86_64.h` the agent
 *     runs) and `repro_hcr_dispatch_table.c` in ONE translation unit, the way
 *     `repro_hcr_agent.c` includes them. The quiescence state is a static of
 *     that unit, so this composition can read `begin_count`.
 *   otherwise: `repro_hcr_dispatch_table.c` is its own translation unit,
 *     linked beside this one, the way
 *     `libs/repro_hcr_agent/src/repro_hcr_agent/dispatch_table.nim`
 *     `{.compile:}`s it for `patchElfGotPlt` and `patchElfGotPltTx`.
 *
 * MODES (argv[1]):
 *
 *   handshake <caller.so> <workers>
 *     One patch of an unbound slot while <workers> threads spin. Reports the
 *     quiescence handshakes (`begin_count`) counted around the call. Agent
 *     composition only.
 *   race <caller.so> <workers> <trials>
 *     Per trial: load a fresh copy of the caller image (its slot unbound),
 *     release <workers> threads into their first call through the slot, and
 *     patch the slot from this thread at the same moment. Afterwards one more
 *     call through the slot says whether the patch is still there.
 *
 * Output: one JSON object on stdout.
 *
 * ONE ACCOMMODATION, and why it is not a mock. Today the rewriter also makes
 * the slot's page read-only after the store, even when the page was writable
 * (a separate defect in `repro_hcr_dispatch_restore_protection`). A lazy
 * binding that stores into the slot after the patch would then die with
 * SIGSEGV instead of overwriting the patch, and the trial would end in a crash
 * rather than in the state this test is about. So the target handles a write
 * fault on the slot's own page by making that page writable again and letting
 * the store go through: exactly what happens once the page keeps the
 * protection it had (under partial RELRO, the default, `.got.plt` stays
 * writable after load; that is what lazy binding writes into). Every such
 * fault is counted and reported, and the test asserts it never happens to a
 * lazy-binding store once the patch is made under quiescence; any other fault
 * still kills the process.
 */

#ifndef _GNU_SOURCE
#define _GNU_SOURCE 1
#endif

#ifndef GOTQ_ROLE
#define GOTQ_ROLE 0
#endif

/* The name the slot binds by. The slow-binding arm passes a very long one
 * (-DGOTQ_SYMBOL_NAME="..."), so that the loader's lazy binding of the slot,
 * which hashes the name and compares it in full, stays inside the loader for
 * tens of microseconds instead of one or two. */
#ifndef GOTQ_SYMBOL_NAME
#define GOTQ_SYMBOL_NAME "gotq_callee"
#endif

#if GOTQ_ROLE == 1

long gotq_callee(long x) __asm__(GOTQ_SYMBOL_NAME);
__attribute__((noinline)) long gotq_callee(long x) { return x + 1; }
__attribute__((noinline)) long gotq_replacement(long x) { return x + 1000; }

#elif GOTQ_ROLE == 2

extern long gotq_callee(long x) __asm__(GOTQ_SYMBOL_NAME);
long gotq_call(long x) { return gotq_callee(x); }

#else /* GOTQ_ROLE == 0: the target */

#if defined(GOTQ_AGENT_COMPOSITION)
#include "repro_hcr_linux_x86_64_probe.c"
#include "repro_hcr_dispatch_table.c"
#else
#include "repro_hcr_dispatch_table.h"
#endif

#include <dlfcn.h>
#include <elf.h>
#include <link.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/auxv.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <time.h>
#include <ucontext.h>
#include <unistd.h>

#define GOTQ_MAX_WORKERS 32
#define GOTQ_FILTER "libgotq_caller"
#define GOTQ_SYMBOL GOTQ_SYMBOL_NAME

typedef long (*gotq_fn)(long);

static uint64_t gotq_now_ns(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

/* ---------------------------------------------------------------------------
 * The slot, located independently of the code under test: the test's own
 * reading of the caller image's dynamic section, used for the preconditions
 * (the slot is unbound and the image was set up for lazy binding) and for the
 * write-fault accommodation's page.
 * ------------------------------------------------------------------------- */

typedef struct gotq_slot_query {
  void **slot;
  uintptr_t *pltgot;
} gotq_slot_query;

static int gotq_locate_callback(struct dl_phdr_info *info, size_t size,
                                void *data) {
  gotq_slot_query *query = (gotq_slot_query *)data;
  const ElfW(Dyn) *dyn = NULL;
  const ElfW(Rela) *rela = NULL;
  const ElfW(Sym) *symtab = NULL;
  const char *strtab = NULL;
  size_t relasz = 0;
  uintptr_t pltgot = 0;
  int i;
  (void)size;
  if (info->dlpi_name == NULL || strstr(info->dlpi_name, GOTQ_FILTER) == NULL) {
    return 0;
  }
  for (i = 0; i < info->dlpi_phnum; ++i) {
    if (info->dlpi_phdr[i].p_type == PT_DYNAMIC) {
      dyn = (const ElfW(Dyn) *)(info->dlpi_addr + info->dlpi_phdr[i].p_vaddr);
    }
  }
  if (dyn == NULL) return 0;
  for (; dyn->d_tag != DT_NULL; ++dyn) {
    /* glibc relocates these d_ptr entries in place on x86_64. */
    if (dyn->d_tag == DT_JMPREL) rela = (const ElfW(Rela) *)dyn->d_un.d_ptr;
    if (dyn->d_tag == DT_PLTRELSZ) relasz = dyn->d_un.d_val;
    if (dyn->d_tag == DT_SYMTAB) symtab = (const ElfW(Sym) *)dyn->d_un.d_ptr;
    if (dyn->d_tag == DT_STRTAB) strtab = (const char *)dyn->d_un.d_ptr;
    if (dyn->d_tag == DT_PLTGOT) pltgot = (uintptr_t)dyn->d_un.d_ptr;
  }
  if (rela == NULL || symtab == NULL || strtab == NULL) return 0;
  for (size_t k = 0; k < relasz / sizeof(ElfW(Rela)); ++k) {
    const char *name = strtab + symtab[ELF64_R_SYM(rela[k].r_info)].st_name;
    if (strcmp(name, GOTQ_SYMBOL) == 0) {
      query->slot = (void **)(info->dlpi_addr + rela[k].r_offset);
      query->pltgot = (uintptr_t *)pltgot;
      return 1;
    }
  }
  return 0;
}

/* The dynamic loader's executable segment, to attribute a fault to it. */
static uintptr_t gotq_loader_lo, gotq_loader_hi;

static int gotq_loader_callback(struct dl_phdr_info *info, size_t size,
                                void *data) {
  uintptr_t base = (uintptr_t)getauxval(AT_BASE);
  int i;
  (void)size;
  (void)data;
  if (base == 0 || info->dlpi_addr != base) return 0;
  for (i = 0; i < info->dlpi_phnum; ++i) {
    const ElfW(Phdr) *ph = &info->dlpi_phdr[i];
    if (ph->p_type == PT_LOAD && (ph->p_flags & PF_X) != 0) {
      gotq_loader_lo = info->dlpi_addr + ph->p_vaddr;
      gotq_loader_hi = gotq_loader_lo + ph->p_memsz;
    }
  }
  return 1;
}

/* ---------------------------------------------------------------------------
 * The write-fault accommodation described in the header.
 * ------------------------------------------------------------------------- */

static volatile uintptr_t gotq_fault_page_lo, gotq_fault_page_hi;
static volatile long gotq_faults_on_slot_page;
static volatile long gotq_faults_from_loader;

static void gotq_on_segv(int signo, siginfo_t *info, void *context) {
  ucontext_t *uc = (ucontext_t *)context;
  uintptr_t address = (uintptr_t)info->si_addr;
  uintptr_t pc = (uintptr_t)uc->uc_mcontext.gregs[REG_RIP];
  (void)signo;
  if (info->si_code == SEGV_ACCERR && address >= gotq_fault_page_lo &&
      address < gotq_fault_page_hi) {
    __atomic_fetch_add(&gotq_faults_on_slot_page, 1, __ATOMIC_ACQ_REL);
    if (pc >= gotq_loader_lo && pc < gotq_loader_hi) {
      __atomic_fetch_add(&gotq_faults_from_loader, 1, __ATOMIC_ACQ_REL);
    }
    syscall(SYS_mprotect, (void *)gotq_fault_page_lo,
            (size_t)(gotq_fault_page_hi - gotq_fault_page_lo),
            PROT_READ | PROT_WRITE);
    return;
  }
  /* Not ours: die of it with the default action. */
  signal(SIGSEGV, SIG_DFL);
}

static void gotq_install_fault_accommodation(void) {
  struct sigaction action;
  memset(&action, 0, sizeof(action));
  action.sa_sigaction = gotq_on_segv;
  action.sa_flags = SA_SIGINFO | SA_NODEFER;
  sigemptyset(&action.sa_mask);
  if (sigaction(SIGSEGV, &action, NULL) != 0) {
    fprintf(stderr, "GOTQ-SETUP sigaction(SIGSEGV) failed\n");
    exit(20);
  }
}

/* ---------------------------------------------------------------------------
 * Workers: spin until released, make ONE call through the slot, report.
 * ------------------------------------------------------------------------- */

typedef struct gotq_observation {
  long result;
  uint64_t start_ns;
  uint64_t end_ns;
} gotq_observation;

static gotq_fn volatile gotq_current_call;
static volatile unsigned gotq_generation;
static volatile int gotq_done;
static volatile int gotq_stop;
static gotq_observation gotq_obs[GOTQ_MAX_WORKERS];

static void *gotq_worker(void *arg) {
  int id = (int)(intptr_t)arg;
  unsigned seen = 0;
  for (;;) {
    unsigned generation;
    gotq_fn fn;
    uint64_t start_at;
    while ((generation = __atomic_load_n(&gotq_generation, __ATOMIC_ACQUIRE)) ==
           seen) {
      if (__atomic_load_n(&gotq_stop, __ATOMIC_ACQUIRE)) return NULL;
      __builtin_ia32_pause();
    }
    seen = generation;
    fn = __atomic_load_n(&gotq_current_call, __ATOMIC_ACQUIRE);
    /* Workers are spread 40 ns apart, so the ones that are on a CPU when
     * released reach the slot one after another rather than at one instant. */
    start_at = gotq_now_ns() + (uint64_t)id * 40u;
    while (gotq_now_ns() < start_at) __builtin_ia32_pause();
    if (fn != NULL) {
      gotq_obs[id].start_ns = gotq_now_ns();
      gotq_obs[id].result = fn((long)id);
      gotq_obs[id].end_ns = gotq_now_ns();
    }
    __atomic_fetch_add(&gotq_done, 1, __ATOMIC_ACQ_REL);
  }
}

static int gotq_start_workers(pthread_t *threads, int workers) {
  int i;
  for (i = 0; i < workers; ++i) {
    if (pthread_create(&threads[i], NULL, gotq_worker, (void *)(intptr_t)i) != 0) {
      return -1;
    }
  }
  return 0;
}

static void gotq_stop_workers(pthread_t *threads, int workers) {
  int i;
  __atomic_store_n(&gotq_stop, 1, __ATOMIC_RELEASE);
  for (i = 0; i < workers; ++i) pthread_join(threads[i], NULL);
}

/* One freshly loaded caller image, its slot located and preconditions read. */
typedef struct gotq_image {
  void *handle;
  gotq_fn call;
  void *callee;
  void *replacement;
  void **slot;
  int lazy_setup;     /* the loader set .got.plt[2] (its resolver) */
  int unbound;        /* the slot does not hold the callee's address */
} gotq_image;

static int gotq_load(const char *path, gotq_image *image) {
  gotq_slot_query query;
  memset(image, 0, sizeof(*image));
  memset(&query, 0, sizeof(query));
  image->handle = dlopen(path, RTLD_LAZY | RTLD_LOCAL);
  if (image->handle == NULL) {
    fprintf(stderr, "GOTQ-SETUP dlopen %s: %s\n", path, dlerror());
    return -1;
  }
  image->call = (gotq_fn)dlsym(image->handle, "gotq_call");
  image->callee = dlsym(image->handle, GOTQ_SYMBOL);
  image->replacement = dlsym(image->handle, "gotq_replacement");
  dl_iterate_phdr(gotq_locate_callback, &query);
  if (image->call == NULL || image->callee == NULL ||
      image->replacement == NULL || query.slot == NULL ||
      query.pltgot == NULL) {
    fprintf(stderr, "GOTQ-SETUP symbols or slot not found\n");
    return -1;
  }
  image->slot = query.slot;
  image->lazy_setup = query.pltgot[2] != 0;
  image->unbound = *query.slot != image->callee;
  {
    uintptr_t page = (uintptr_t)sysconf(_SC_PAGESIZE);
    gotq_fault_page_lo = (uintptr_t)query.slot & ~(page - 1);
    gotq_fault_page_hi = gotq_fault_page_lo + page;
  }
  return 0;
}

static void gotq_unload(gotq_image *image) {
  gotq_fault_page_lo = 0;
  gotq_fault_page_hi = 0;
  if (image->handle != NULL) dlclose(image->handle);
  image->handle = NULL;
}

#if defined(GOTQ_AGENT_COMPOSITION)
static int gotq_mode_handshake(const char *path, int workers) {
  pthread_t threads[GOTQ_MAX_WORKERS];
  gotq_image image;
  void *old = NULL;
  uint64_t before;
  uint64_t after;
  long post;
  int rc;
  if (gotq_load(path, &image) != 0) return 10;
  if (gotq_start_workers(threads, workers) != 0) return 11;
  /* Let every worker reach its spin loop before the patch. */
  usleep(20000);
  before = repro_hcr_lx_quiesce.begin_count;
  rc = repro_hcr_patch_elf_got_plt_tx(repro_hcr_dispatch_begin_transaction(),
                                      GOTQ_FILTER, GOTQ_SYMBOL,
                                      image.replacement, &old);
  after = repro_hcr_lx_quiesce.begin_count;
  post = image.call(7);
  gotq_stop_workers(threads, workers);
  printf("{\"mode\":\"handshake\",\"composition\":\"agent\",\"workers\":%d,"
         "\"rc\":%d,\"begin_count_before\":%llu,\"begin_count_after\":%llu,"
         "\"held_after\":%d,\"last_status\":%d,\"signalled\":%d,"
         "\"parked\":%d,\"resumed\":%d,\"unbound_before\":%d,"
         "\"lazy_setup\":%d,\"post_call\":%ld,\"faults_on_slot_page\":%ld}\n",
         workers, rc, (unsigned long long)before, (unsigned long long)after,
         repro_hcr_lx_quiesce.held, (int)repro_hcr_lx_quiesce.last_status,
         (int)repro_hcr_lx_quiesce.signalled_count,
         (int)repro_hcr_lx_quiesce.parked_count,
         (int)repro_hcr_lx_quiesce.resumed_count, image.unbound,
         image.lazy_setup, post, (long)gotq_faults_on_slot_page);
  repro_hcr_dispatch_clear_rollback_log();
  gotq_unload(&image);
  return 0;
}
#endif

static int gotq_mode_race(const char *path, int workers, int trials) {
  pthread_t threads[GOTQ_MAX_WORKERS];
  long applied = 0, refused = 0, lost = 0, refused_but_written = 0;
  long unbound_before = 0, lazy_setup = 0, contested = 0, racing = 0;
  long racing_applied = 0;
  long worker_calls_to_callee = 0, worker_calls_to_replacement = 0;
  long worker_calls_other = 0;
  long first_lost = -1;
  long rc_counts[8] = {0};
  int trial;
  if (gotq_start_workers(threads, workers) != 0) return 11;
  usleep(20000);
  for (trial = 0; trial < trials; ++trial) {
    gotq_image image;
    void *old = NULL;
    uint64_t t0, t1;
    long post;
    uint64_t delay_ns;
    int rc;
    int i;
    int overlapped = 0;
    int racing_worker = 0;
    if (gotq_load(path, &image) != 0) return 10;
    unbound_before += image.unbound;
    lazy_setup += image.lazy_setup;
    for (i = 0; i < workers; ++i) memset(&gotq_obs[i], 0, sizeof(gotq_obs[i]));
    /* How long this thread waits after the release before it patches: 0 to
     * 10 us in 40 ns steps, then the sweep again. The store lands within
     * about half a microsecond of the call and a released worker reaches the
     * slot one to a few microseconds after the release, so a fixed delay
     * would leave which one comes first to the host's timing; swept, the run
     * covers patches made before, during and after the first lazy
     * bindings. */
    delay_ns = (uint64_t)(trial % 250) * 40u;
    __atomic_store_n(&gotq_done, 0, __ATOMIC_RELEASE);
    __atomic_store_n(&gotq_current_call, image.call, __ATOMIC_RELEASE);
    __atomic_fetch_add(&gotq_generation, 1u, __ATOMIC_ACQ_REL);
    {
      uint64_t patch_at = gotq_now_ns() + delay_ns;
      while (gotq_now_ns() < patch_at) __builtin_ia32_pause();
    }
    t0 = gotq_now_ns();
    rc = repro_hcr_patch_elf_got_plt_tx(repro_hcr_dispatch_begin_transaction(),
                                        GOTQ_FILTER, GOTQ_SYMBOL,
                                        image.replacement, &old);
    t1 = gotq_now_ns();
    while (__atomic_load_n(&gotq_done, __ATOMIC_ACQUIRE) < workers) {
      __builtin_ia32_pause();
    }
    post = image.call(7);
    if (rc == 0) {
      applied += 1;
      if (post != 7 + 1000) {
        lost += 1;
        if (first_lost < 0) first_lost = trial;
      }
    } else {
      refused += 1;
      /* A refusal's contract: nothing was written. */
      if (post != 7 + 1) refused_but_written += 1;
    }
    rc_counts[(rc < 0 ? -rc : rc) & 7] += 1;
    for (i = 0; i < workers; ++i) {
      long expected_callee = (long)i + 1;
      long expected_replacement = (long)i + 1000;
      if (gotq_obs[i].result == expected_callee) {
        worker_calls_to_callee += 1;
        /* This worker went through the slot before the patch was in it,
         * while the patch call was still running: the race was run. */
        if (gotq_obs[i].start_ns < t1) racing_worker = 1;
      } else if (gotq_obs[i].result == expected_replacement) {
        worker_calls_to_replacement += 1;
      } else {
        worker_calls_other += 1;
      }
      if (gotq_obs[i].start_ns <= t1 && gotq_obs[i].end_ns >= t0) {
        overlapped = 1;
      }
    }
    contested += overlapped;
    racing += racing_worker;
    if (racing_worker && rc == 0) racing_applied += 1;
    repro_hcr_dispatch_clear_rollback_log();
    __atomic_store_n(&gotq_current_call, (gotq_fn)NULL, __ATOMIC_RELEASE);
    gotq_unload(&image);
  }
  gotq_stop_workers(threads, workers);
  printf("{\"mode\":\"race\","
#if defined(GOTQ_AGENT_COMPOSITION)
         "\"composition\":\"agent\","
#else
         "\"composition\":\"standalone\","
#endif
         "\"workers\":%d,\"trials\":%d,\"applied\":%ld,\"refused\":%ld,"
         "\"lost\":%ld,\"first_lost_trial\":%ld,\"refused_but_written\":%ld,"
         "\"unbound_before\":%ld,\"lazy_setup\":%ld,\"contested\":%ld,"
         "\"racing\":%ld,\"racing_applied\":%ld,"
         "\"worker_calls_to_callee\":%ld,\"worker_calls_to_replacement\":%ld,"
         "\"worker_calls_other\":%ld,\"faults_on_slot_page\":%ld,"
         "\"faults_from_loader\":%ld,\"rc_counts\":[%ld,%ld,%ld,%ld,%ld,%ld,%ld,%ld],"
         "\"online_cpus\":%ld}\n",
         workers, trials, applied, refused, lost, first_lost,
         refused_but_written, unbound_before, lazy_setup, contested, racing,
         racing_applied,
         worker_calls_to_callee, worker_calls_to_replacement,
         worker_calls_other, (long)gotq_faults_on_slot_page,
         (long)gotq_faults_from_loader, rc_counts[0], rc_counts[1],
         rc_counts[2], rc_counts[3], rc_counts[4], rc_counts[5], rc_counts[6],
         rc_counts[7], sysconf(_SC_NPROCESSORS_ONLN));
  return 0;
}

int main(int argc, char **argv) {
  int workers;
  if (argc < 4) {
    fprintf(stderr, "usage: %s handshake|race <caller.so> <workers> [trials]\n",
            argv[0]);
    return 2;
  }
  workers = atoi(argv[3]);
  if (workers < 1 || workers > GOTQ_MAX_WORKERS) return 2;
  dl_iterate_phdr(gotq_loader_callback, NULL);
  gotq_install_fault_accommodation();
  setvbuf(stdout, NULL, _IONBF, 0);
  if (strcmp(argv[1], "race") == 0 && argc >= 5) {
    return gotq_mode_race(argv[2], workers, atoi(argv[4]));
  }
#if defined(GOTQ_AGENT_COMPOSITION)
  if (strcmp(argv[1], "handshake") == 0) {
    return gotq_mode_handshake(argv[2], workers);
  }
#endif
  return 2;
}

#endif /* GOTQ_ROLE */
