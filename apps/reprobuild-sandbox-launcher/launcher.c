/* MSVC pedantically deprecates `fopen` / `strerror` / `strcpy` despite
 * their being portable C99. The launcher's hot path is Linux; the
 * Windows compile is a no-op stub so the secure-CRT alternatives are
 * Windows-only churn for no security benefit. Define is a no-op on
 * clang/gcc. */
#define _CRT_SECURE_NO_WARNINGS

/*
 * reprobuild-sandbox-launcher
 * ===========================
 *
 * C3: small native launcher that reads a runtime bind-mount manifest,
 * sets up a user + mount namespace, performs the bind mounts, then
 * execve()s the wrapped target binary.
 *
 * Language choice (C): tracker for C3 P1 deliverable.
 *
 *   * No extra toolchain (libc + Linux kernel headers only).
 *   * No allocator-runtime overhead -- the launcher's whole job is
 *     ``unshare/mount/execve`` and we want sub-100 ms wall clock.
 *   * Single static binary; ships under the package prefix without
 *     dragging in a Rust or Nim runtime.
 *
 * Manifest format (see ``MANIFEST-FORMAT.md`` next to this file)
 * --------------------------------------------------------------
 *
 *   Lines are UTF-8. Comments start with ``#``. Blank lines ignored.
 *   Each non-empty/non-comment line is one of:
 *
 *     <source>:<target>:<flags>
 *
 *   ``flags`` is a comma-separated set; currently supported:
 *
 *     ``bind``      MS_BIND
 *     ``rbind``     MS_BIND | MS_REC
 *     ``ro``        adds MS_RDONLY (applied via a remount second
 *                   mount(2) call -- Linux ignores MS_RDONLY on the
 *                   initial bind, hence the remount).
 *
 *   ``source`` and ``target`` MUST be absolute. ``target`` is
 *   evaluated inside the new mount namespace and is created via
 *   ``mkdir -p`` semantics under ``/`` if missing.
 *
 *   Two special directives may appear (no colon-separated arguments):
 *
 *     ``proc``       mount procfs at /proc (after the bind set is up)
 *     ``sys``        mount sysfs at /sys (no-op if not requested)
 *
 *   Special key/value lines (single key = value, no quoting):
 *
 *     ``exec=/abs/path/to/bin``      target binary (required; usually
 *                                    overridden via --exec on the CLI)
 *     ``cwd=/abs/path``              chdir after namespace setup
 *
 *   W2 runtime=wine key/value lines (additive; runtime=native is the
 *   default and preserves the C3 behaviour exactly):
 *
 *     ``runtime=wine``               select the WINE launcher path; when
 *                                    set, three more keys are required.
 *     ``wine_prefix=/abs/path``      WINEPREFIX root on the host; bound
 *                                    into the namespace and exported as
 *                                    $WINEPREFIX before execve().
 *     ``wine_exec=C:/path/to.exe``   the path WINE will execute; may be
 *                                    a WINE drive-letter form
 *                                    (``C:/...``) or a POSIX path
 *                                    inside the prefix. Passed verbatim
 *                                    to wine.
 *     ``wine_bin=/abs/path``         WINE binary (defaults to
 *                                    /usr/bin/wine if absent).
 *
 *   D2 runtime=darling key/value lines (additive; symmetric to W2 wine):
 *
 *     ``runtime=darling``            select the Darling launcher path;
 *                                    when set, three more keys are
 *                                    required.
 *     ``darling_prefix=/abs/path``   DPREFIX root on the host; bound
 *                                    into the namespace (read-write —
 *                                    Darling writes overlay state) and
 *                                    exported as $DPREFIX before
 *                                    execve().
 *     ``darling_exec=/Applications/repro-store/<hash>/bin/<binary>``
 *                                    the macOS-style POSIX path Darling
 *                                    will execute; expressed relative
 *                                    to the DPREFIX overlay root.
 *                                    Passed verbatim to ``darling shell``
 *                                    (positional form per D1 P3 —
 *                                    ``--command`` is NOT supported by
 *                                    current Darling).
 *     ``darling_bin=/abs/path``      Darling launcher binary (defaults
 *                                    to /usr/bin/darling if absent).
 *
 *   M6 reprobuild-buildusers key/value lines (additive; OFF unless the
 *   manifest explicitly carries them, which only a system/shared-store
 *   install ever emits):
 *
 *     ``build_uid=<n>``              numeric uid of the system build
 *                                    account this build must run as.
 *     ``build_gid=<n>``              numeric gid of the build group.
 *
 *   Both must be present together and both must be non-zero. They are
 *   honoured only when the launcher itself is running as real root; an
 *   unprivileged launcher that is handed them fails closed (exit 6)
 *   rather than silently running the build as the calling user.
 *
 *   When these keys are ABSENT -- the default, per-user, namespace
 *   sandboxed shape -- not one instruction of the build-user path
 *   executes and the launcher behaves exactly as it did before M6.
 *
 *   Empty and comment lines are ignored. Any other line the parser does
 *   not recognise fails the manifest (see MANIFEST-FORMAT.md, "Forward
 *   compatibility").
 *
 * CLI surface
 * -----------
 *
 *   reprobuild-sandbox-launcher
 *     --manifest <path>      manifest file (required)
 *     [--exec <path>]        override exec= line in manifest
 *     [--verbose]            log bind operations to stderr
 *     [--dry-run]            parse + validate; do not unshare/mount
 *     [-- <argv>...]         arguments forwarded to the target
 *
 * Exit codes
 * ----------
 *
 *   0    success (executed; child's exit code if --wait, else execve
 *        replaces the launcher).
 *   1    argument / manifest parse error.
 *   2    unshare(2) failed.
 *   3    mount(2) failed.
 *   4    execve(2) failed.
 *   5    other I/O error.
 *   6    build-user privilege drop failed (M6 buildusers mode only;
 *        never reachable unless the manifest carries build_uid=).
 *
 * Windows
 * -------
 *
 * Windows isn't the production target for the foreign-package sandbox
 * (Linux distros are the target). On Windows we compile a no-op stub
 * that just execve()s the target without setting up any namespaces;
 * the binary still parses the manifest so cross-platform tooling can
 * exercise the parser path.
 */

#define _GNU_SOURCE
#include <errno.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>

#ifdef _WIN32
#  include <process.h>
#  include <io.h>
#  define PATH_SEP_C '\\'
/* Shim setenv() onto _putenv_s. The Windows path uses setenv() for
 * the WINE-runtime env exports; on Windows we fall through to
 * `_execv` regardless and let the (no-op stub) process inherit the
 * env we set here, so semantic parity is sufficient. */
static int setenv(const char *name, const char *value, int overwrite) {
    if (!overwrite && getenv(name) != NULL) return 0;
    return _putenv_s(name, value);
}
#else
#  include <fcntl.h>
#  include <sched.h>
#  include <signal.h>
#  include <grp.h>
#  include <sys/mount.h>
#  include <sys/wait.h>
#  include <unistd.h>
#  define PATH_SEP_C '/'
#endif

/* ---------------------------------------------------------------------- */
/* Constants                                                               */
/* ---------------------------------------------------------------------- */

#define MAX_LINE        4096
#define MAX_MOUNTS      512
#define MAX_PATH_LEN    1024
#define MAX_EXEC_ARGS   128

/* ---------------------------------------------------------------------- */
/* Types                                                                   */
/* ---------------------------------------------------------------------- */

typedef enum {
    OP_BIND,
    OP_RBIND,
    OP_PROC,
    OP_SYS
} mount_op_kind_t;

typedef struct {
    mount_op_kind_t kind;
    char source[MAX_PATH_LEN];
    char target[MAX_PATH_LEN];
    int  read_only;
} mount_op_t;

typedef struct {
    mount_op_t ops[MAX_MOUNTS];
    int        n_ops;
    char       exec_path[MAX_PATH_LEN];
    char       cwd[MAX_PATH_LEN];
    /* W2 runtime=wine extensions; runtime[0]=='\0' means native. */
    char       runtime[32];
    char       wine_prefix[MAX_PATH_LEN];
    char       wine_exec[MAX_PATH_LEN];
    char       wine_bin[MAX_PATH_LEN];
    /* D2 runtime=darling extensions; shape mirrors the wine_* triple. */
    char       darling_prefix[MAX_PATH_LEN];
    char       darling_exec[MAX_PATH_LEN];
    char       darling_bin[MAX_PATH_LEN];
    /* M6 reprobuild-buildusers: optional system build-user mode.
     * build_user_set stays 0 for every manifest that does not name a
     * build account, which is what a default per-user install emits.
     * Everything downstream keys off this flag, so the default path
     * is not merely "the flag is false" -- it is the identical code. */
    int        build_user_set;
    unsigned   build_uid;
    unsigned   build_gid;
} manifest_t;

static int g_verbose = 0;
static int g_dry_run = 0;

/* ---------------------------------------------------------------------- */
/* Logging                                                                 */
/* ---------------------------------------------------------------------- */

static void vlog(const char *fmt, ...) {
    if (!g_verbose) return;
    va_list ap;
    va_start(ap, fmt);
    fprintf(stderr, "[launcher] ");
    vfprintf(stderr, fmt, ap);
    fprintf(stderr, "\n");
    va_end(ap);
}

static void err_log(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    fprintf(stderr, "launcher error: ");
    vfprintf(stderr, fmt, ap);
    fprintf(stderr, "\n");
    va_end(ap);
}

/* ---------------------------------------------------------------------- */
/* String helpers                                                          */
/* ---------------------------------------------------------------------- */

static void rstrip(char *s) {
    size_t n = strlen(s);
    while (n > 0 && (s[n-1] == '\n' || s[n-1] == '\r' ||
                     s[n-1] == ' ' || s[n-1] == '\t')) {
        s[--n] = '\0';
    }
}

static char *lstrip(char *s) {
    while (*s == ' ' || *s == '\t') s++;
    return s;
}

static int starts_with(const char *s, const char *prefix) {
    return strncmp(s, prefix, strlen(prefix)) == 0;
}

static int copy_field(char *dst, size_t cap, const char *src) {
    size_t n = strlen(src);
    if (n + 1 > cap) {
        err_log("field too long (%zu chars, max %zu): %s", n, cap-1, src);
        return -1;
    }
    memcpy(dst, src, n + 1);
    return 0;
}

/* ---------------------------------------------------------------------- */
/* Manifest parsing                                                        */
/* ---------------------------------------------------------------------- */

/* M6 buildusers: strict base-10 unsigned parse. Rejects empty input,
 * trailing garbage, signs and overflow. A sloppy parse here would be a
 * silent "ran as uid 0" bug, so nothing is tolerated. */
static int parse_uint_field(const char *src, unsigned *out) {
    if (src == NULL || *src == '\0') return -1;
    for (const char *q = src; *q != '\0'; q++) {
        if (*q < '0' || *q > '9') return -1;
    }
    errno = 0;
    char *end = NULL;
    unsigned long v = strtoul(src, &end, 10);
    if (errno != 0 || end == src || *end != '\0') return -1;
    if (v > 0xFFFFFFFFUL) return -1;
    *out = (unsigned)v;
    return 0;
}

static int parse_flags(const char *flags, int *ro) {
    *ro = 0;
    int saw_bind = 0;
    char buf[256];
    if (strlen(flags) + 1 > sizeof(buf)) return -1;
    memcpy(buf, flags, strlen(flags) + 1);

    char *p = buf;
    while (p && *p) {
        char *comma = strchr(p, ',');
        if (comma) *comma = '\0';
        if (strcmp(p, "bind") == 0) {
            saw_bind = 1;
        } else if (strcmp(p, "rbind") == 0) {
            saw_bind = 1;
        } else if (strcmp(p, "ro") == 0) {
            *ro = 1;
        } else if (strlen(p) == 0) {
            /* ignore */
        } else {
            err_log("unknown flag in manifest: '%s'", p);
            return -1;
        }
        if (comma) p = comma + 1;
        else break;
    }
    if (!saw_bind) {
        err_log("flags must include 'bind' or 'rbind'");
        return -1;
    }
    return 0;
}

/* Return non-zero if path looks absolute. POSIX = leading '/'.
 * Windows-friendly forms (used by the cross-platform smoke test):
 *   X:/foo, X:\foo  --  drive-letter absolute
 *   //host/share   --  UNC
 * We accept both shapes; the Windows launcher is a no-op stub so
 * the path just gets forwarded to _execv() unchanged.
 */
static int is_absolute_path(const char *s) {
    if (s[0] == '/') return 1;
#ifdef _WIN32
    if (s[0] != '\0' && s[1] == ':' &&
        (s[2] == '/' || s[2] == '\\')) return 1;
#endif
    return 0;
}

/* Split a "<source>:<target>:<flags>" line.
 *
 * On Linux the source is always POSIX-absolute (begins with '/'),
 * the target is always POSIX-absolute, and a simple left-to-right
 * strchr(':') walk works.
 *
 * On Windows the manifest writer (Nim's normSepsForward) translates
 * backslashes to forward slashes; sources may LOOK like
 * "D:/store/prefixes/foo" — the leading "D:" introduces a colon
 * that's NOT the source/target delimiter. We scan from the RIGHT to
 * find the LAST ':' (flags separator) and the previous ':' (target
 * separator), so a Windows drive-letter source ":<n>" survives
 * intact.
 */
static int split_mount_line(char *line, char **src, char **tgt,
                            char **flags) {
    size_t n = strlen(line);
    if (n == 0) return -1;
    /* Last ':' -> separator between target and flags. */
    char *last_colon = NULL;
    for (size_t i = n; i > 0; i--) {
        if (line[i-1] == ':') { last_colon = &line[i-1]; break; }
    }
    if (!last_colon || last_colon == line) return -1;
    /* Second-to-last ':' -> separator between source and target. */
    char *second_last = NULL;
    for (char *p = last_colon - 1; p >= line; p--) {
        if (*p == ':') { second_last = p; break; }
    }
    if (!second_last || second_last == line) return -1;
    *second_last = '\0';
    *last_colon  = '\0';
    *src   = line;
    *tgt   = second_last + 1;
    *flags = last_colon + 1;
    return 0;
}

static int parse_mount_line(manifest_t *m, char *line) {
    if (m->n_ops >= MAX_MOUNTS) {
        err_log("manifest exceeds MAX_MOUNTS (%d)", MAX_MOUNTS);
        return -1;
    }

    char *src, *tgt, *flags;
    if (split_mount_line(line, &src, &tgt, &flags) != 0) {
        err_log("malformed bind line (need 'src:tgt:flags'): %s", line);
        return -1;
    }

    if (!is_absolute_path(src)) {
        err_log("source must be absolute: %s", src);
        return -1;
    }
    if (!is_absolute_path(tgt)) {
        err_log("target must be absolute: %s", tgt);
        return -1;
    }

    int ro = 0;
    int is_rbind = (strstr(flags, "rbind") != NULL);
    if (parse_flags(flags, &ro) != 0) return -1;

    mount_op_t *op = &m->ops[m->n_ops++];
    op->kind = is_rbind ? OP_RBIND : OP_BIND;
    op->read_only = ro;
    if (copy_field(op->source, sizeof(op->source), src) != 0) return -1;
    if (copy_field(op->target, sizeof(op->target), tgt) != 0) return -1;
    return 0;
}

static int parse_manifest(const char *path, manifest_t *m) {
    FILE *fp = fopen(path, "r");
    if (!fp) {
        err_log("cannot open manifest '%s': %s", path, strerror(errno));
        return -1;
    }

    memset(m, 0, sizeof(*m));
    /* M6 buildusers: both keys must appear, or neither. */
    int saw_build_uid = 0, saw_build_gid = 0;
    char line[MAX_LINE];
    int lineno = 0;
    while (fgets(line, sizeof(line), fp)) {
        lineno++;
        rstrip(line);
        char *p = lstrip(line);
        if (*p == '\0' || *p == '#') continue;

        if (starts_with(p, "exec=")) {
            if (copy_field(m->exec_path, sizeof(m->exec_path), p + 5) != 0) {
                fclose(fp); return -1;
            }
            continue;
        }
        if (starts_with(p, "cwd=")) {
            if (copy_field(m->cwd, sizeof(m->cwd), p + 4) != 0) {
                fclose(fp); return -1;
            }
            continue;
        }
        /* W2: runtime / wine_* keys. */
        if (starts_with(p, "runtime=")) {
            if (copy_field(m->runtime, sizeof(m->runtime), p + 8) != 0) {
                fclose(fp); return -1;
            }
            continue;
        }
        if (starts_with(p, "wine_prefix=")) {
            if (copy_field(m->wine_prefix, sizeof(m->wine_prefix), p + 12) != 0) {
                fclose(fp); return -1;
            }
            continue;
        }
        if (starts_with(p, "wine_exec=")) {
            if (copy_field(m->wine_exec, sizeof(m->wine_exec), p + 10) != 0) {
                fclose(fp); return -1;
            }
            continue;
        }
        if (starts_with(p, "wine_bin=")) {
            if (copy_field(m->wine_bin, sizeof(m->wine_bin), p + 9) != 0) {
                fclose(fp); return -1;
            }
            continue;
        }
        /* D2: darling_* keys (symmetric to wine_*). */
        if (starts_with(p, "darling_prefix=")) {
            if (copy_field(m->darling_prefix, sizeof(m->darling_prefix),
                           p + 15) != 0) {
                fclose(fp); return -1;
            }
            continue;
        }
        if (starts_with(p, "darling_exec=")) {
            if (copy_field(m->darling_exec, sizeof(m->darling_exec),
                           p + 13) != 0) {
                fclose(fp); return -1;
            }
            continue;
        }
        if (starts_with(p, "darling_bin=")) {
            if (copy_field(m->darling_bin, sizeof(m->darling_bin),
                           p + 12) != 0) {
                fclose(fp); return -1;
            }
            continue;
        }
        /* M6: build_uid= / build_gid= (reprobuild-buildusers mode). */
        if (starts_with(p, "build_uid=")) {
            if (parse_uint_field(p + 10, &m->build_uid) != 0) {
                err_log("bad build_uid value at %s:%d: '%s'",
                        path, lineno, p + 10);
                fclose(fp); return -1;
            }
            saw_build_uid = 1;
            continue;
        }
        if (starts_with(p, "build_gid=")) {
            if (parse_uint_field(p + 10, &m->build_gid) != 0) {
                err_log("bad build_gid value at %s:%d: '%s'",
                        path, lineno, p + 10);
                fclose(fp); return -1;
            }
            saw_build_gid = 1;
            continue;
        }
        if (strcmp(p, "proc") == 0) {
            if (m->n_ops >= MAX_MOUNTS) { fclose(fp); return -1; }
            mount_op_t *op = &m->ops[m->n_ops++];
            op->kind = OP_PROC;
            strcpy(op->target, "/proc");
            continue;
        }
        if (strcmp(p, "sys") == 0) {
            if (m->n_ops >= MAX_MOUNTS) { fclose(fp); return -1; }
            mount_op_t *op = &m->ops[m->n_ops++];
            op->kind = OP_SYS;
            strcpy(op->target, "/sys");
            continue;
        }
        /* default: source:target:flags */
        if (parse_mount_line(m, p) != 0) {
            err_log("at %s:%d", path, lineno);
            fclose(fp);
            return -1;
        }
    }
    fclose(fp);

    /* M6 buildusers validation. Fail closed on every half-specified or
     * privilege-preserving shape rather than quietly falling back to
     * "run the build as whoever invoked us". */
    if (saw_build_uid != saw_build_gid) {
        err_log("build_uid= and build_gid= must be given together "
                "(%s has only %s)", path,
                saw_build_uid ? "build_uid" : "build_gid");
        return -1;
    }
    if (saw_build_uid) {
        if (m->build_uid == 0 || m->build_gid == 0) {
            err_log("build_uid/build_gid must not be 0: a build user that "
                    "is root is not a build user (%s)", path);
            return -1;
        }
        m->build_user_set = 1;
    }
    return 0;
}

/* ---------------------------------------------------------------------- */
/* Directory creation (mkdir -p inside the namespace)                      */
/* ---------------------------------------------------------------------- */

#ifdef _WIN32
/* Silence the unused-function warning on Windows where ensure_dir is
   only referenced from the Linux mount path. */
__attribute__((unused))
#endif
static int ensure_dir(const char *path) {
    /* mkdir -p semantics. ``path`` is absolute. */
    if (path[0] != '/') return -1;

    char buf[MAX_PATH_LEN];
    size_t n = strlen(path);
    if (n + 1 > sizeof(buf)) return -1;
    memcpy(buf, path, n + 1);

    /* iterate over each '/' and mkdir intermediate */
    for (size_t i = 1; i <= n; i++) {
        if (buf[i] == '/' || buf[i] == '\0') {
            char saved = buf[i];
            buf[i] = '\0';
#ifdef _WIN32
            /* MSYS/mingw provides a POSIX-style mkdir() with one
               argument; native MSVC has _mkdir(). We pick the POSIX
               form because that's what MSYS GCC produces by default,
               and the Windows path is a no-op stub anyway -- the
               launcher's Windows codepath never actually calls
               ensure_dir(). */
            extern int mkdir(const char *path);
            (void)mkdir(buf);
#else
            if (mkdir(buf, 0755) != 0 && errno != EEXIST) {
                /* tolerate EROFS on the read-only root */
                if (errno != EROFS) {
                    err_log("mkdir '%s' failed: %s", buf, strerror(errno));
                    return -1;
                }
            }
#endif
            buf[i] = saved;
        }
    }
    return 0;
}

/* ---------------------------------------------------------------------- */
/* Namespace + mount setup (Linux)                                         */
/* ---------------------------------------------------------------------- */

#ifndef _WIN32

static int write_file(const char *path, const char *content) {
    int fd = open(path, O_WRONLY);
    if (fd < 0) return -1;
    size_t n = strlen(content);
    ssize_t w = write(fd, content, n);
    close(fd);
    return (w == (ssize_t)n) ? 0 : -1;
}

static int setup_userns_id_map(uid_t outer_uid, gid_t outer_gid) {
    /* In a freshly created user namespace, we need to write uid_map +
       gid_map (after disabling setgroups). This makes the unprivileged
       caller appear as root *inside* the namespace, which is required
       for mount(2) calls. */
    if (write_file("/proc/self/setgroups", "deny") != 0) {
        /* This file appeared in Linux 3.19. Older kernels don't have
           it. We tolerate ENOENT; otherwise hard-fail. */
        if (errno != ENOENT) {
            err_log("setgroups deny failed: %s", strerror(errno));
            return -1;
        }
    }
    char buf[128];
    snprintf(buf, sizeof(buf), "0 %u 1\n", (unsigned)outer_uid);
    if (write_file("/proc/self/uid_map", buf) != 0) {
        err_log("uid_map write failed: %s", strerror(errno));
        return -1;
    }
    snprintf(buf, sizeof(buf), "0 %u 1\n", (unsigned)outer_gid);
    if (write_file("/proc/self/gid_map", buf) != 0) {
        err_log("gid_map write failed: %s", strerror(errno));
        return -1;
    }
    return 0;
}

/* Track already-bound targets so a manifest that lists the same target
 * twice (e.g. W2 wine_prefix overlapping with a per-package payload
 * subtree) does not produce a double-bind error. The second bind is
 * silently skipped — Linux would otherwise stack the bind, which is
 * usually fine, but stacked binds confuse cleanup and surprise the
 * eventual --umount-on-exit code path. */
static char g_bound_targets[MAX_MOUNTS][MAX_PATH_LEN];
static int  g_n_bound_targets = 0;

static int already_bound(const char *target) {
    for (int i = 0; i < g_n_bound_targets; i++) {
        if (strcmp(g_bound_targets[i], target) == 0) return 1;
    }
    return 0;
}

static void remember_bound(const char *target) {
    if (g_n_bound_targets >= MAX_MOUNTS) return;
    size_t n = strlen(target);
    if (n + 1 > MAX_PATH_LEN) return;
    memcpy(g_bound_targets[g_n_bound_targets], target, n + 1);
    g_n_bound_targets++;
}

static int do_bind(const mount_op_t *op) {
    if (g_dry_run) {
        vlog("dry-run bind: %s -> %s%s", op->source, op->target,
             op->read_only ? " (ro)" : "");
        return 0;
    }
    if (already_bound(op->target)) {
        vlog("bind: %s -> %s skipped (target already bound)",
             op->source, op->target);
        return 0;
    }
    if (ensure_dir(op->target) != 0) return -1;

    unsigned long flags = MS_BIND;
    if (op->kind == OP_RBIND) flags |= MS_REC;
    if (mount(op->source, op->target, NULL, flags, NULL) != 0) {
        err_log("bind mount %s -> %s failed: %s",
                op->source, op->target, strerror(errno));
        return -1;
    }
    if (op->read_only) {
        flags |= MS_REMOUNT | MS_RDONLY;
        if (mount(op->source, op->target, NULL, flags, NULL) != 0) {
            err_log("remount ro %s failed: %s",
                    op->target, strerror(errno));
            return -1;
        }
    }
    remember_bound(op->target);
    vlog("bind: %s -> %s%s", op->source, op->target,
         op->read_only ? " (ro)" : "");
    return 0;
}

static int do_proc(void) {
    if (g_dry_run) { vlog("dry-run proc"); return 0; }
    if (ensure_dir("/proc") != 0) return -1;
    if (mount("proc", "/proc", "proc", 0, NULL) != 0) {
        err_log("mount /proc failed: %s", strerror(errno));
        return -1;
    }
    return 0;
}

static int do_sys(void) {
    if (g_dry_run) { vlog("dry-run sys"); return 0; }
    if (ensure_dir("/sys") != 0) return -1;
    if (mount("sysfs", "/sys", "sysfs", 0, NULL) != 0) {
        err_log("mount /sys failed: %s", strerror(errno));
        return -1;
    }
    return 0;
}

static int setup_namespace(const manifest_t *m) {
    uid_t outer_uid = getuid();
    gid_t outer_gid = getgid();
    /* Decide whether we need CLONE_NEWUSER. We only need it when the
     * caller is unprivileged — mount(2) inside a mount namespace
     * requires CAP_SYS_ADMIN, and an unprivileged user gets it only
     * via a freshly-created user namespace where we are root.
     *
     * When the caller is already real root (e.g. inside ReproOS
     * where root auto-logs in to a getty + invokes the shim), the
     * mount(2)s are allowed in the host user namespace and we skip
     * CLONE_NEWUSER entirely. This also works around kernels built
     * without CONFIG_USER_NS (which would otherwise fail unshare
     * with EINVAL). */
    int need_userns = (outer_uid != 0);

    if (g_dry_run) {
        vlog("dry-run: would unshare(%sCLONE_NEWNS)",
             need_userns ? "CLONE_NEWUSER|" : "");
    } else {
        int clone_flags = CLONE_NEWNS;
        if (need_userns) clone_flags |= CLONE_NEWUSER;
        if (unshare(clone_flags) != 0) {
            err_log("unshare(%sNEWNS) failed: %s",
                    need_userns ? "NEWUSER|" : "", strerror(errno));
            return -2;
        }
        if (need_userns) {
            if (setup_userns_id_map(outer_uid, outer_gid) != 0) return -2;
        }
        /* Make the mount namespace's propagation private so bind mounts
           don't leak back to the host. */
        if (mount("none", "/", NULL, MS_REC | MS_PRIVATE, NULL) != 0) {
            err_log("remount-private failed: %s", strerror(errno));
            return -3;
        }
    }

    for (int i = 0; i < m->n_ops; i++) {
        const mount_op_t *op = &m->ops[i];
        int rc = 0;
        switch (op->kind) {
            case OP_BIND:
            case OP_RBIND: rc = do_bind(op);  break;
            case OP_PROC:  rc = do_proc();    break;
            case OP_SYS:   rc = do_sys();     break;
        }
        if (rc != 0) return -3;
    }

    if (m->cwd[0] != '\0' && !g_dry_run) {
        if (chdir(m->cwd) != 0) {
            err_log("chdir '%s' failed: %s", m->cwd, strerror(errno));
            return -5;
        }
    }
    return 0;
}

/* M6 reprobuild-buildusers: irreversibly become the system build
 * account before handing control to the build.
 *
 * Called only when the manifest carried build_uid=/build_gid=. For the
 * default per-user manifest this returns at the first line having
 * touched nothing, so the default sandbox path is byte-for-byte the
 * pre-M6 path rather than a differently-configured one.
 *
 * Ordering is the whole security argument:
 *   setgroups(0) first  -- drop the supplementary set while still root;
 *                          doing it after setuid() is not permitted and
 *                          would silently leave root's groups attached.
 *   setgid() second     -- once uid is dropped we can no longer change gid.
 *   setuid() last       -- the irreversible step.
 *
 * Every one of those is then re-read back out of the kernel, and we
 * additionally prove the drop is irreversible by requiring that
 * seteuid(0) FAILS. A check that only read the values we just asked for
 * would pass even if the kernel had ignored us. */
static int drop_to_build_user(const manifest_t *m) {
    if (!m->build_user_set) return 0;   /* default path: nothing happens */

    if (getuid() != 0) {
        err_log("build_uid=%u requested but launcher runs as uid %u; "
                "the system build-user mode needs real root. Refusing to "
                "run the build as the calling user.",
                m->build_uid, (unsigned)getuid());
        return -6;
    }
    if (setgroups(0, NULL) != 0) {
        err_log("setgroups(0) failed: %s", strerror(errno));
        return -6;
    }
    if (setgid((gid_t)m->build_gid) != 0) {
        err_log("setgid(%u) failed: %s", m->build_gid, strerror(errno));
        return -6;
    }
    if (setuid((uid_t)m->build_uid) != 0) {
        err_log("setuid(%u) failed: %s", m->build_uid, strerror(errno));
        return -6;
    }

    /* Read the credentials back from the kernel rather than trusting
     * that the three calls above did what they returned 0 for. */
    if (getuid() != (uid_t)m->build_uid || geteuid() != (uid_t)m->build_uid) {
        err_log("privilege drop did not stick: uid=%u euid=%u wanted=%u",
                (unsigned)getuid(), (unsigned)geteuid(), m->build_uid);
        return -6;
    }
    if (getgid() != (gid_t)m->build_gid || getegid() != (gid_t)m->build_gid) {
        err_log("gid drop did not stick: gid=%u egid=%u wanted=%u",
                (unsigned)getgid(), (unsigned)getegid(), m->build_gid);
        return -6;
    }
    /* Must be irreversible. If we can climb back to root the build is
     * not contained and we must not exec it. */
    if (seteuid(0) == 0) {
        err_log("privilege drop is reversible (regained euid 0); refusing");
        return -6;
    }

    vlog("build user: dropped to uid=%u gid=%u (irreversible)",
         m->build_uid, m->build_gid);
    return 0;
}

#endif /* !_WIN32 */

/* ---------------------------------------------------------------------- */
/* Argument parsing + main                                                 */
/* ---------------------------------------------------------------------- */

static void print_help(void) {
    fputs(
"reprobuild-sandbox-launcher -- C3 sandbox launcher\n"
"\n"
"Usage:\n"
"  reprobuild-sandbox-launcher --manifest=<path> [options] -- <argv>...\n"
"\n"
"Options:\n"
"  --manifest=<path>   bind-mount manifest (required)\n"
"  --exec=<path>       override exec= line from the manifest\n"
"  --verbose           log every bind operation to stderr\n"
"  --dry-run           parse + validate the manifest; do not unshare\n"
"  --help              this message\n"
"\n"
"Everything after a literal ``--`` is forwarded to the wrapped binary\n"
"as argv[1..].\n",
        stdout);
}

int main(int argc, char **argv) {
    const char *manifest_path = NULL;
    const char *exec_override = NULL;
    int i = 1;
    int double_dash = -1;
    for (; i < argc; i++) {
        if (strcmp(argv[i], "--") == 0) { double_dash = i; break; }
        if (strcmp(argv[i], "--help") == 0 || strcmp(argv[i], "-h") == 0) {
            print_help(); return 0;
        } else if (strcmp(argv[i], "--verbose") == 0) {
            g_verbose = 1;
        } else if (strcmp(argv[i], "--dry-run") == 0) {
            g_dry_run = 1;
        } else if (starts_with(argv[i], "--manifest=")) {
            manifest_path = argv[i] + strlen("--manifest=");
        } else if (strcmp(argv[i], "--manifest") == 0 && i + 1 < argc) {
            manifest_path = argv[++i];
        } else if (starts_with(argv[i], "--exec=")) {
            exec_override = argv[i] + strlen("--exec=");
        } else if (strcmp(argv[i], "--exec") == 0 && i + 1 < argc) {
            exec_override = argv[++i];
        } else {
            err_log("unknown argument: %s", argv[i]);
            return 1;
        }
    }
    if (!manifest_path) {
        err_log("--manifest is required");
        print_help();
        return 1;
    }

    manifest_t m;
    if (parse_manifest(manifest_path, &m) != 0) return 1;

    if (exec_override) {
        if (copy_field(m.exec_path, sizeof(m.exec_path), exec_override) != 0) {
            return 1;
        }
    }

    /* W2/D2: runtime=wine/darling validation. When runtime=wine or
     * runtime=darling is set, the launcher does NOT require an exec=
     * line — the actual executable is {wine,darling}_bin and the
     * user-facing target is {wine,darling}_exec. */
    int is_wine_runtime    = (strcmp(m.runtime, "wine")    == 0);
    int is_darling_runtime = (strcmp(m.runtime, "darling") == 0);
    if (m.runtime[0] != '\0' &&
        !is_wine_runtime && !is_darling_runtime &&
        strcmp(m.runtime, "native") != 0) {
        err_log("unknown runtime=%s (supported: native, wine, darling)",
                m.runtime);
        return 1;
    }
    if (is_wine_runtime) {
        if (m.wine_prefix[0] == '\0') {
            err_log("runtime=wine requires wine_prefix=");
            return 1;
        }
        if (m.wine_exec[0] == '\0') {
            err_log("runtime=wine requires wine_exec=");
            return 1;
        }
        if (m.wine_bin[0] == '\0') {
            /* Default to /usr/bin/wine. */
            if (copy_field(m.wine_bin, sizeof(m.wine_bin),
                           "/usr/bin/wine") != 0) {
                return 1;
            }
        }
    } else if (is_darling_runtime) {
        if (m.darling_prefix[0] == '\0') {
            err_log("runtime=darling requires darling_prefix=");
            return 1;
        }
        if (m.darling_exec[0] == '\0') {
            err_log("runtime=darling requires darling_exec=");
            return 1;
        }
        if (m.darling_bin[0] == '\0') {
            /* Default to /usr/bin/darling. */
            if (copy_field(m.darling_bin, sizeof(m.darling_bin),
                           "/usr/bin/darling") != 0) {
                return 1;
            }
        }
    } else {
        if (m.exec_path[0] == '\0') {
            err_log("no exec= line in manifest and no --exec override");
            return 1;
        }
    }

    if (is_wine_runtime) {
        vlog("manifest=%s runtime=wine wine_bin=%s wine_exec=%s "
             "wine_prefix=%s n_ops=%d",
             manifest_path, m.wine_bin, m.wine_exec, m.wine_prefix,
             m.n_ops);
    } else if (is_darling_runtime) {
        vlog("manifest=%s runtime=darling darling_bin=%s darling_exec=%s "
             "darling_prefix=%s n_ops=%d",
             manifest_path, m.darling_bin, m.darling_exec, m.darling_prefix,
             m.n_ops);
    } else {
        vlog("manifest=%s exec=%s n_ops=%d",
             manifest_path, m.exec_path, m.n_ops);
    }

#ifdef _WIN32
    /* Windows: stub. Validate parsed manifest, then exec the target. */
    vlog("windows: namespace setup skipped (no-op stub)");
#else
    int rc = setup_namespace(&m);
    if (rc != 0) {
        return -rc;  /* exit code: -(-2) = 2, etc. */
    }
#endif

    /* W2 runtime=wine: verify drive_c exists post-bind, set WINE env
     * vars, and rewrite argv to invoke wine_bin with wine_exec as its
     * first argument. */
    if (is_wine_runtime) {
#ifndef _WIN32
        if (!g_dry_run) {
            char drive_c[MAX_PATH_LEN];
            int n = snprintf(drive_c, sizeof(drive_c), "%s/drive_c",
                             m.wine_prefix);
            if (n <= 0 || n >= (int)sizeof(drive_c)) {
                err_log("wine_prefix path too long: %s", m.wine_prefix);
                return 1;
            }
            struct stat st;
            if (stat(drive_c, &st) != 0 || !S_ISDIR(st.st_mode)) {
                err_log("wine_prefix has no drive_c/: %s "
                        "(did you forget to bind-mount the prefix?)",
                        drive_c);
                return 5;
            }
        }
#endif
        if (setenv("WINEPREFIX", m.wine_prefix, 1) != 0) {
            err_log("setenv WINEPREFIX failed: %s", strerror(errno));
            return 5;
        }
        /* Suppress fixme/warn channel + Mono/Gecko nags. The manifest
         * may override these later; for the PoC we hard-wire the
         * defaults from docs/multi-os-windows-runtime.md. */
        setenv("WINEDEBUG", "-all", 0);
        setenv("WINEDLLOVERRIDES", "mscoree,mshtml=", 0);
        vlog("wine env: WINEPREFIX=%s WINEDEBUG=%s WINEDLLOVERRIDES=%s",
             m.wine_prefix,
             getenv("WINEDEBUG") ? getenv("WINEDEBUG") : "(unset)",
             getenv("WINEDLLOVERRIDES") ?
                getenv("WINEDLLOVERRIDES") : "(unset)");
    }

    /* D2 runtime=darling: verify Applications/ exists post-bind, set
     * DPREFIX, and rewrite argv to invoke darling_bin via the
     * positional `shell <exec> <args>` form. Mirrors the wine block
     * one-for-one (Darling's prefix shape is Applications/ instead of
     * drive_c/). */
    if (is_darling_runtime) {
#ifndef _WIN32
        if (!g_dry_run) {
            char apps_dir[MAX_PATH_LEN];
            int n = snprintf(apps_dir, sizeof(apps_dir),
                             "%s/Applications", m.darling_prefix);
            if (n <= 0 || n >= (int)sizeof(apps_dir)) {
                err_log("darling_prefix path too long: %s",
                        m.darling_prefix);
                return 1;
            }
            struct stat st;
            if (stat(apps_dir, &st) != 0 || !S_ISDIR(st.st_mode)) {
                err_log("darling_prefix has no Applications/: %s "
                        "(did you forget to bind-mount the prefix? "
                        "or run darling-prefix-init.sh?)",
                        apps_dir);
                return 5;
            }
        }
#endif
        if (setenv("DPREFIX", m.darling_prefix, 1) != 0) {
            err_log("setenv DPREFIX failed: %s", strerror(errno));
            return 5;
        }
        vlog("darling env: DPREFIX=%s", m.darling_prefix);
    }

    /* Build argv for the child.
     *
     * Native runtime:
     *   argv[0] = m.exec_path
     *   argv[1..] = post-`--` forwarded args
     *
     * runtime=wine:
     *   argv[0] = m.wine_bin
     *   argv[1] = m.wine_exec
     *   argv[2..] = post-`--` forwarded args
     *
     * runtime=darling:
     *   argv[0] = m.darling_bin
     *   argv[1] = "shell"           (Darling sub-command per D1 P3)
     *   argv[2] = m.darling_exec
     *   argv[3..] = post-`--` forwarded args
     */
    char *child_argv[MAX_EXEC_ARGS];
    int ci = 0;
    const char *exec_target;
    if (is_wine_runtime) {
        child_argv[ci++] = m.wine_bin;
        child_argv[ci++] = m.wine_exec;
        exec_target = m.wine_bin;
    } else if (is_darling_runtime) {
        child_argv[ci++] = m.darling_bin;
        child_argv[ci++] = (char *)"shell";
        child_argv[ci++] = m.darling_exec;
        exec_target = m.darling_bin;
    } else {
        child_argv[ci++] = m.exec_path;
        exec_target = m.exec_path;
    }
    if (double_dash >= 0) {
        for (int j = double_dash + 1; j < argc && ci < MAX_EXEC_ARGS - 1; j++) {
            child_argv[ci++] = argv[j];
        }
    }
    child_argv[ci] = NULL;

    if (g_dry_run) {
        if (m.build_user_set) {
            vlog("dry-run: would drop to build uid=%u gid=%u",
                 m.build_uid, m.build_gid);
        }
        vlog("dry-run: would execve(%s)", exec_target);
        for (int j = 0; j < ci; j++) {
            vlog("  argv[%d]=%s", j, child_argv[j]);
        }
        return 0;
    }

    /* M6 buildusers: the last thing before execv, so that every mount
     * above still ran with the privilege it needed and nothing after
     * this point holds root. No-op unless the manifest named a build
     * account. */
#ifndef _WIN32
    if (drop_to_build_user(&m) != 0) return 6;
#else
    if (m.build_user_set) {
        err_log("build_uid=/build_gid= are Linux-only; refusing to honour "
                "a build-user manifest on this platform");
        return 6;
    }
#endif

#ifdef _WIN32
    /* _execv on Windows replaces the current process. */
    if (_execv(exec_target, (const char *const *)child_argv) < 0) {
        err_log("_execv '%s' failed: %s", exec_target, strerror(errno));
        return 4;
    }
#else
    if (execv(exec_target, child_argv) < 0) {
        err_log("execv '%s' failed: %s", exec_target, strerror(errno));
        return 4;
    }
#endif
    return 4; /* unreachable */
}
