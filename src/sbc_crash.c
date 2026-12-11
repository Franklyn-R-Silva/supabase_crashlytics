// The signal handler of docs/contract.md section 5.2. Everything the handler
// needs is captured before the crash (directory, random id seed, metadata,
// module table); the handler itself only unwinds, formats and writes.

#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif

#include "sbc_crash.h"
#include "sbc_images.h"

#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>  // rename
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/ucontext.h>
#include <time.h>
#include <unistd.h>
#include <unwind.h>

#if defined(__linux__) || defined(__ANDROID__)
#include <sys/prctl.h>
#include <sys/syscall.h>
#endif

#if defined(__APPLE__)
#include "sbc_apple.h"
#endif

// Unwinding strategy, chosen per architecture.
//
// arm64 (Android and Apple) walks the frame-record chain (x29) from the
// ucontext: the ABI keeps it on Apple and clang keeps it by default on
// Android, it crosses Dart AOT frames (libapp.so has no unwind tables), and it
// takes no lock. Each read goes through a pipe, so a smashed frame pointer
// ends the walk with EFAULT instead of faulting inside the handler.
//
// arm, x86 and x86_64 omit the frame pointer by default, so a frame-pointer
// walk stops after a frame or two there. They use _Unwind_Backtrace, which
// reads the unwind tables (.ARM.exidx, .eh_frame) and crosses the signal frame
// through the annotated sigreturn trampolines of bionic and glibc. It starts
// in this handler, so frames are skipped until the faulting pc comes up. It
// is not formally async-signal-safe (it can take the loader lock), the price
// of getting frames at all on those architectures, which on Android are
// mostly emulators and old devices.
//
// SBC_UNWIND_FP forces the frame-pointer walk on other architectures, so the
// host tests (x86_64) also run it, built with -fno-omit-frame-pointer.
#if defined(__aarch64__) || defined(SBC_UNWIND_FP)
#define SBC_USE_FP 1
#endif

#define SBC_MAX_FRAMES 128
#define SBC_MAX_IMAGES 1024
#define SBC_METADATA_CAP (1024 * 1024)
#define SBC_DIR_CAP 512
// A frame pointer further than this above sp is not on this thread's stack.
#define SBC_MAX_STACK ((uintptr_t)64 * 1024 * 1024)

typedef struct {
  int count;
  sbc_image items[SBC_MAX_IMAGES];
} sbc_table;

static const int g_signals[] = {SIGSEGV, SIGBUS, SIGABRT, SIGILL, SIGFPE, SIGTRAP};
#define SBC_SIGNAL_COUNT ((int)(sizeof g_signals / sizeof g_signals[0]))

// Serializes the writers; the handler never takes it.
static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static int g_installed;
static char g_dir[SBC_DIR_CAP];
static unsigned char g_seed[16];
static struct sigaction g_previous[SBC_SIGNAL_COUNT];
// Opened at install and closed first thing in the handler, so a process out
// of descriptors still has one for the report and two for the unwinder's pipe.
static atomic_int g_spare_fds[3] = {-1, -1, -1};

// Set once a handler runs. Writers check it under g_lock and stop, so they
// never overwrite the buffer the handler is reading: each writer fills the
// buffer that is not current and then publishes it.
static atomic_int g_handling;
static char g_metadata[2][SBC_METADATA_CAP];
static _Atomic(const char *) g_metadata_current;
static sbc_table g_tables[2];
static _Atomic(sbc_table *) g_images_current;

// Test seam: the host tests replace it to act while a handler runs.
__attribute__((weak, visibility("hidden"))) void sbc_test_in_handler(int sig) { (void)sig; }

// --- Setup, off the signal path -------------------------------------------

static void sbc_snapshot_images_locked(void) {
  sbc_table *current = atomic_load(&g_images_current);
  sbc_table *next = current == &g_tables[0] ? &g_tables[1] : &g_tables[0];
  next->count = sbc_images_snapshot(next->items, SBC_MAX_IMAGES);
  atomic_store(&g_images_current, next);
}

void sbc_refresh_images(void) {
  pthread_mutex_lock(&g_lock);
  if (!atomic_load(&g_handling)) sbc_snapshot_images_locked();
  pthread_mutex_unlock(&g_lock);
}

void sbc_set_metadata(const char *json) {
  pthread_mutex_lock(&g_lock);
  if (!atomic_load(&g_handling)) {
    const char *current = atomic_load(&g_metadata_current);
    char *next = current == g_metadata[0] ? g_metadata[1] : g_metadata[0];
    size_t n = json == NULL ? 0 : strlen(json);
    if (n == 0) {
      memcpy(next, "{}", 3);
    } else if (n >= SBC_METADATA_CAP) {
      // Cutting the text would leave broken JSON in every later report.
      static const char truncated[] = "{\"truncated\":true}";
      memcpy(next, truncated, sizeof truncated);
    } else {
      memcpy(next, json, n + 1);
    }
    atomic_store(&g_metadata_current, next);
  }
  pthread_mutex_unlock(&g_lock);
}

static int sbc_mkdirs(const char *path, size_t n) {
  char p[SBC_DIR_CAP];
  memcpy(p, path, n + 1);
  for (size_t i = 1; i <= n; i++) {
    if (p[i] != '/' && p[i] != '\0') continue;
    char c = p[i];
    p[i] = '\0';
    // An existing parent the app may not write to fails with EACCES; only
    // the final check below matters.
    mkdir(p, 0700);
    p[i] = c;
  }
  struct stat st;
  return stat(path, &st) == 0 && S_ISDIR(st.st_mode) ? 0 : -1;
}

static void sbc_handle(int sig, siginfo_t *info, void *context);

int sbc_install(const char *reports_dir) {
  if (reports_dir == NULL) return -1;
  size_t n = strlen(reports_dir);
  if (n == 0 || n >= SBC_DIR_CAP) return -1;

  pthread_mutex_lock(&g_lock);
  int rc = 0;
  if (!g_installed) {
    rc = sbc_mkdirs(reports_dir, n);
    if (rc == 0) {
      memcpy(g_dir, reports_dir, n + 1);

      // The handler mixes the pid and the time into this, so ids stay unique
      // across forks and even if /dev/urandom cannot be read.
      int fd = open("/dev/urandom", O_RDONLY | O_CLOEXEC);
      if (fd >= 0) {
        ssize_t got = read(fd, g_seed, sizeof g_seed);
        (void)got;
        close(fd);
      }

      sbc_snapshot_images_locked();
      for (int i = 0; i < 3; i++) atomic_store(&g_spare_fds[i], open("/dev/null", O_RDONLY | O_CLOEXEC));

      size_t stack_size = (size_t)SIGSTKSZ * 4;
      if (stack_size < 64 * 1024) stack_size = 64 * 1024;
      stack_t old;
      if (sigaltstack(NULL, &old) == 0 && ((old.ss_flags & SS_DISABLE) || old.ss_size < stack_size)) {
        stack_t ss = {0};
        ss.ss_sp = malloc(stack_size);
        ss.ss_size = stack_size;
        if (ss.ss_sp != NULL && sigaltstack(&ss, NULL) != 0) free(ss.ss_sp);
      }
#if defined(__APPLE__)
      // sigaltstack covers this thread only; the hook gives every thread
      // started later one too, so a stack overflow there is reported.
      sbc_apple_install_thread_altstacks();
#endif

      struct sigaction sa;
      memset(&sa, 0, sizeof sa);
      sa.sa_sigaction = sbc_handle;
      sigemptyset(&sa.sa_mask);
      sa.sa_flags = SA_SIGINFO | SA_ONSTACK;
      for (int i = 0; i < SBC_SIGNAL_COUNT; i++) sigaction(g_signals[i], &sa, &g_previous[i]);
      g_installed = 1;
    }
  }
  pthread_mutex_unlock(&g_lock);
  return rc;
}

// --- Signal path: async-signal-safe only ----------------------------------

typedef struct {
  uintptr_t pc, lr, fp, sp;
} sbc_regs;

static void sbc_regs_from(const ucontext_t *uc, sbc_regs *r) {
  memset(r, 0, sizeof *r);
#if defined(__APPLE__) && defined(__aarch64__)
  r->pc = (uintptr_t)uc->uc_mcontext->__ss.__pc;
  r->lr = (uintptr_t)uc->uc_mcontext->__ss.__lr;
  r->fp = (uintptr_t)uc->uc_mcontext->__ss.__fp;
  r->sp = (uintptr_t)uc->uc_mcontext->__ss.__sp;
#elif defined(__APPLE__) && defined(__x86_64__)
  r->pc = uc->uc_mcontext->__ss.__rip;
  r->fp = uc->uc_mcontext->__ss.__rbp;
  r->sp = uc->uc_mcontext->__ss.__rsp;
#elif defined(__aarch64__)
  r->pc = uc->uc_mcontext.pc;
  r->lr = uc->uc_mcontext.regs[30];
  r->fp = uc->uc_mcontext.regs[29];
  r->sp = uc->uc_mcontext.sp;
#elif defined(__arm__)
  r->pc = uc->uc_mcontext.arm_pc;
  r->lr = uc->uc_mcontext.arm_lr;
  r->fp = uc->uc_mcontext.arm_fp;
  r->sp = uc->uc_mcontext.arm_sp;
#elif defined(__x86_64__)
  r->pc = (uintptr_t)uc->uc_mcontext.gregs[REG_RIP];
  r->fp = (uintptr_t)uc->uc_mcontext.gregs[REG_RBP];
  r->sp = (uintptr_t)uc->uc_mcontext.gregs[REG_RSP];
#elif defined(__i386__)
  r->pc = (uintptr_t)uc->uc_mcontext.gregs[REG_EIP];
  r->fp = (uintptr_t)uc->uc_mcontext.gregs[REG_EBP];
  r->sp = (uintptr_t)uc->uc_mcontext.gregs[REG_ESP];
#else
#error "supabase_crashlytics: unsupported architecture"
#endif
}

#ifdef SBC_USE_FP
// Return addresses signed with pointer authentication (arm64 system
// libraries) carry the signature in their high bits.
static uintptr_t sbc_strip(uintptr_t p) {
#if defined(__aarch64__)
  register uintptr_t x30 __asm__("x30") = p;
  __asm__("hint #7" : "+r"(x30));  // xpaclri; a no-op without pointer authentication
  return x30;
#else
  return p;
#endif
}

// The kernel copies through the pipe and answers EFAULT for memory that
// cannot be read, where a plain load would fault inside the handler.
static int sbc_read(const int probe[2], uintptr_t address, void *out, size_t n) {
  if (write(probe[1], (const void *)address, n) != (ssize_t)n) return 0;
  return read(probe[0], out, n) == (ssize_t)n;
}

static int sbc_unwind(const sbc_regs *r, uintptr_t *pcs) {
  int n = 0;
  pcs[n++] = r->pc;
  uintptr_t lr = sbc_strip(r->lr);
  // In a leaf function (or a call through a null pointer) the caller is only
  // in lr; in any other function lr repeats the first frame record below.
  if (lr != 0) pcs[n++] = lr;
  int probe[2];
  if (pipe(probe) != 0) return n;
  uintptr_t fp = r->fp;
  for (int first = 1; n < SBC_MAX_FRAMES; first = 0) {
    if (fp < r->sp || fp - r->sp > SBC_MAX_STACK || fp % sizeof(uintptr_t) != 0) break;
    uintptr_t record[2];
    if (!sbc_read(probe, fp, record, sizeof record)) break;
    uintptr_t ret = sbc_strip(record[1]);
    if (ret == 0) break;
    if (!(first && ret == lr)) pcs[n++] = ret;
    // Frames only grow toward the stack's base; anything else is a loop or garbage.
    if (record[0] <= fp) break;
    fp = record[0];
  }
  close(probe[0]);
  close(probe[1]);
  return n;
}
#else
typedef struct {
  uintptr_t *pcs;
  int n;
  uintptr_t fault_pc;
  int crossed;
} sbc_walk;

static _Unwind_Reason_Code sbc_walk_frame(struct _Unwind_Context *context, void *arg) {
  sbc_walk *w = arg;
  uintptr_t ip = (uintptr_t)_Unwind_GetIP(context);
  if (!w->crossed) {
    // Frames of this handler and the sigreturn trampoline come first.
    w->crossed = ip == w->fault_pc;
    return _URC_NO_REASON;
  }
  if (ip == 0 || w->n >= SBC_MAX_FRAMES) return _URC_END_OF_STACK;
  w->pcs[w->n++] = ip;
  return _URC_NO_REASON;
}

static int sbc_unwind(const sbc_regs *r, uintptr_t *pcs) {
  pcs[0] = r->pc;
  // shortcut: when the unwinder cannot cross the signal frame (or the pc is
  // not code, as after a call through a null pointer), only frame 0 is kept;
  // a frame-pointer fallback would help only code built with frame pointers.
  sbc_walk w = {pcs, 1, r->pc, 0};
  _Unwind_Backtrace(sbc_walk_frame, &w);
  return w.n;
}
#endif

typedef struct {
  int fd;
  int failed;
  size_t len;
  char buf[1024];
} sbc_out;

static void sbc_flush(sbc_out *o) {
  size_t done = 0;
  while (done < o->len && !o->failed) {
    ssize_t w = write(o->fd, o->buf + done, o->len - done);
    if (w > 0) {
      done += (size_t)w;
    } else if (w < 0 && errno == EINTR) {
      continue;
    } else {
      o->failed = 1;
    }
  }
  o->len = 0;
}

static void sbc_put(sbc_out *o, const char *s, size_t n) {
  while (n > 0) {
    if (o->len == sizeof o->buf) sbc_flush(o);
    size_t k = sizeof o->buf - o->len;
    if (k > n) k = n;
    memcpy(o->buf + o->len, s, k);
    o->len += k;
    s += k;
    n -= k;
  }
}

static void sbc_puts(sbc_out *o, const char *s) { sbc_put(o, s, strlen(s)); }

static const char g_hex[] = "0123456789abcdef";

// "0x" and at least `digits` hex digits (at most 2 * sizeof(uintptr_t)).
static void sbc_put_hex(sbc_out *o, uintptr_t v, int digits) {
  char tmp[2 + 2 * sizeof(uintptr_t)];
  size_t i = sizeof tmp;
  do {
    tmp[--i] = g_hex[v & 15];
    v >>= 4;
    digits--;
  } while (v != 0 || digits > 0);
  tmp[--i] = 'x';
  tmp[--i] = '0';
  sbc_put(o, tmp + i, sizeof tmp - i);
}

static void sbc_put_dec(sbc_out *o, long long v) {
  char tmp[24];
  size_t i = sizeof tmp;
  unsigned long long u = v < 0 ? 0ULL - (unsigned long long)v : (unsigned long long)v;
  do {
    tmp[--i] = (char)('0' + u % 10);
    u /= 10;
  } while (u != 0);
  if (v < 0) tmp[--i] = '-';
  sbc_put(o, tmp + i, sizeof tmp - i);
}

typedef struct {
  int sig; /* 0: any signal */
  int code;
  const char *name;
} sbc_code;

static const sbc_code g_codes[] = {
    {SIGSEGV, SEGV_MAPERR, "SEGV_MAPERR"},
    {SIGSEGV, SEGV_ACCERR, "SEGV_ACCERR"},
#ifdef SEGV_BNDERR
    {SIGSEGV, SEGV_BNDERR, "SEGV_BNDERR"},
#endif
#ifdef SEGV_PKUERR
    {SIGSEGV, SEGV_PKUERR, "SEGV_PKUERR"},
#endif
#ifdef SEGV_MTEAERR
    {SIGSEGV, SEGV_MTEAERR, "SEGV_MTEAERR"},
#endif
#ifdef SEGV_MTESERR
    {SIGSEGV, SEGV_MTESERR, "SEGV_MTESERR"},
#endif
    {SIGBUS, BUS_ADRALN, "BUS_ADRALN"},
    {SIGBUS, BUS_ADRERR, "BUS_ADRERR"},
    {SIGBUS, BUS_OBJERR, "BUS_OBJERR"},
#ifdef BUS_MCEERR_AR
    {SIGBUS, BUS_MCEERR_AR, "BUS_MCEERR_AR"},
#endif
#ifdef BUS_MCEERR_AO
    {SIGBUS, BUS_MCEERR_AO, "BUS_MCEERR_AO"},
#endif
    {SIGILL, ILL_ILLOPC, "ILL_ILLOPC"},
    {SIGILL, ILL_ILLOPN, "ILL_ILLOPN"},
    {SIGILL, ILL_ILLADR, "ILL_ILLADR"},
    {SIGILL, ILL_ILLTRP, "ILL_ILLTRP"},
    {SIGILL, ILL_PRVOPC, "ILL_PRVOPC"},
    {SIGILL, ILL_PRVREG, "ILL_PRVREG"},
    {SIGILL, ILL_COPROC, "ILL_COPROC"},
    {SIGILL, ILL_BADSTK, "ILL_BADSTK"},
    {SIGFPE, FPE_INTDIV, "FPE_INTDIV"},
    {SIGFPE, FPE_INTOVF, "FPE_INTOVF"},
    {SIGFPE, FPE_FLTDIV, "FPE_FLTDIV"},
    {SIGFPE, FPE_FLTOVF, "FPE_FLTOVF"},
    {SIGFPE, FPE_FLTUND, "FPE_FLTUND"},
    {SIGFPE, FPE_FLTRES, "FPE_FLTRES"},
    {SIGFPE, FPE_FLTINV, "FPE_FLTINV"},
    {SIGFPE, FPE_FLTSUB, "FPE_FLTSUB"},
    {SIGTRAP, TRAP_BRKPT, "TRAP_BRKPT"},
    {SIGTRAP, TRAP_TRACE, "TRAP_TRACE"},
#ifdef TRAP_BRANCH
    {SIGTRAP, TRAP_BRANCH, "TRAP_BRANCH"},
#endif
#ifdef TRAP_HWBKPT
    {SIGTRAP, TRAP_HWBKPT, "TRAP_HWBKPT"},
#endif
    {0, SI_USER, "SI_USER"},
    {0, SI_QUEUE, "SI_QUEUE"},
#ifdef SI_TKILL
    {0, SI_TKILL, "SI_TKILL"},
#endif
#ifdef SI_KERNEL
    {0, SI_KERNEL, "SI_KERNEL"},
#endif
};

static const char *sbc_code_name(int sig, int code) {
  for (size_t i = 0; i < sizeof g_codes / sizeof g_codes[0]; i++) {
    if (g_codes[i].sig == sig && g_codes[i].code == code) return g_codes[i].name;
  }
  for (size_t i = 0; i < sizeof g_codes / sizeof g_codes[0]; i++) {
    if (g_codes[i].sig == 0 && g_codes[i].code == code) return g_codes[i].name;
  }
  return NULL;
}

static const char *sbc_signal_name(int sig) {
  switch (sig) {
    case SIGSEGV: return "SIGSEGV";
    case SIGBUS: return "SIGBUS";
    case SIGABRT: return "SIGABRT";
    case SIGILL: return "SIGILL";
    case SIGFPE: return "SIGFPE";
    default: return "SIGTRAP";
  }
}

// Sent by kill/raise/abort rather than by a fault of the current instruction.
static int sbc_from_kill(const siginfo_t *info) {
#ifdef __APPLE__
  return info->si_code == 0 || info->si_code >= SI_USER;
#else
  return info->si_code <= 0;
#endif
}

static void sbc_put_thread(sbc_out *o) {
  char name[64] = {0};
#ifdef __APPLE__
  if (pthread_main_np()) {
    sbc_puts(o, "main");
    return;
  }
  pthread_getname_np(pthread_self(), name, sizeof name);
#else
  if ((pid_t)syscall(SYS_gettid) == getpid()) {
    sbc_puts(o, "main");
    return;
  }
  prctl(PR_GET_NAME, (unsigned long)name, 0, 0, 0);
#endif
  name[sizeof name - 1] = '\0';
  for (size_t i = 0; name[i] != '\0'; i++) {
    unsigned char c = (unsigned char)name[i];
    if (c < 0x20 || c >= 0x7f || c == '"' || c == '\\') name[i] = '?';
  }
  sbc_puts(o, name);
}

static int sbc_find_image(const sbc_table *t, uintptr_t pc) {
  if (t == NULL) return -1;
  for (int i = 0; i < t->count; i++) {
    if (pc >= t->items[i].base && pc < t->items[i].end) return i;
  }
  return -1;
}

static void sbc_put_path(char *dst, const char *id, const char *ext) {
  size_t n = strlen(g_dir);
  memcpy(dst, g_dir, n);
  dst[n++] = '/';
  memcpy(dst + n, id, 36);
  n += 36;
  memcpy(dst + n, ext, strlen(ext) + 1);
}

static void sbc_write_report(int sig, const siginfo_t *info, const uintptr_t *pcs, int count,
                             const char *metadata, const sbc_table *images) {
  struct timespec now;
  clock_gettime(CLOCK_REALTIME, &now);
  long long at_ms = (long long)now.tv_sec * 1000 + now.tv_nsec / 1000000;

  unsigned char b[16];
  memcpy(b, g_seed, sizeof b);
  unsigned long long pid = (unsigned long long)getpid();
  unsigned long long ns = (unsigned long long)now.tv_sec * 1000000000ULL + (unsigned long long)now.tv_nsec;
  for (int i = 0; i < 8; i++) {
    b[i] ^= (unsigned char)(pid >> (8 * i));
    b[8 + i] ^= (unsigned char)(ns >> (8 * i));
  }
  b[6] = (unsigned char)((b[6] & 0x0f) | 0x40);
  b[8] = (unsigned char)((b[8] & 0x3f) | 0x80);
  char id[37];
  for (int i = 0, j = 0; i < 16; i++) {
    if (i == 4 || i == 6 || i == 8 || i == 10) id[j++] = '-';
    id[j++] = g_hex[b[i] >> 4];
    id[j++] = g_hex[b[i] & 15];
  }
  id[36] = '\0';

  char tmp_path[SBC_DIR_CAP + 48], json_path[SBC_DIR_CAP + 48];
  sbc_put_path(tmp_path, id, ".tmp");
  sbc_put_path(json_path, id, ".json");

  int module[SBC_MAX_FRAMES];
  for (int i = 0; i < count; i++) module[i] = sbc_find_image(images, pcs[i]);

  sbc_out o;
  o.fd = open(tmp_path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
  if (o.fd < 0) return;
  o.failed = 0;
  o.len = 0;

  sbc_puts(&o, "{\"v\":1,\"id\":\"");
  sbc_puts(&o, id);
  sbc_puts(&o, "\",\"kind\":\"signal\",\"fatal\":true,\"at_ms\":");
  sbc_put_dec(&o, at_ms);
  sbc_puts(&o, ",\"exception_type\":\"");
  sbc_puts(&o, sbc_signal_name(sig));
  sbc_puts(&o, "\",\"message\":\"");
  const char *code = sbc_code_name(sig, info->si_code);
  if (code != NULL) {
    sbc_puts(&o, code);
  } else {
    sbc_puts(&o, "code ");
    sbc_put_dec(&o, info->si_code);
  }
  if (!sbc_from_kill(info)) {
    sbc_puts(&o, " at ");
    sbc_put_hex(&o, (uintptr_t)info->si_addr, 2 * (int)sizeof(uintptr_t));
  }
  sbc_puts(&o, "\",\"thread\":\"");
  sbc_put_thread(&o);

  sbc_puts(&o, "\",\"stack_trace\":\"");
  for (int i = 0; i < count; i++) {
    const sbc_image *image = module[i] >= 0 ? &images->items[module[i]] : NULL;
    if (i > 0) sbc_puts(&o, "\\n");
    sbc_puts(&o, i < 10 ? "#0" : "#");
    sbc_put_dec(&o, i);
    sbc_puts(&o, " pc ");
    sbc_put_hex(&o, image != NULL ? pcs[i] - image->base : pcs[i], 2 * (int)sizeof(uintptr_t));
    sbc_puts(&o, "  ");
    if (image == NULL) {
      sbc_puts(&o, "<unknown>");
      continue;
    }
    sbc_puts(&o, image->name_json);
    if (image->build_id[0] != '\0') {
      sbc_puts(&o, " (BuildId: ");
      sbc_puts(&o, image->build_id);
      sbc_puts(&o, ")");
    }
  }

  sbc_puts(&o, "\",\"frames\":[");
  for (int i = 0; i < count; i++) {
    const sbc_image *image = module[i] >= 0 ? &images->items[module[i]] : NULL;
    sbc_puts(&o, i > 0 ? ",{\"module\":" : "{\"module\":");
    if (image != NULL) {
      sbc_puts(&o, "\"");
      sbc_puts(&o, image->name_json);
      sbc_puts(&o, "\"");
    } else {
      sbc_puts(&o, "null");
    }
    sbc_puts(&o, ",\"address\":\"");
    sbc_put_hex(&o, pcs[i], 1);
    if (image != NULL) {
      sbc_puts(&o, "\",\"offset\":\"");
      sbc_put_hex(&o, pcs[i] - image->base, 1);
      sbc_puts(&o, "\"");
    } else {
      sbc_puts(&o, "\",\"offset\":null");
    }
    sbc_puts(&o, ",\"symbol\":null,\"file\":null,\"line\":null}");
  }

  // Only the modules the frames point into: enough to symbolicate every frame.
  sbc_puts(&o, "],\"images\":[");
  int listed = 0;
  for (int i = 0; i < count; i++) {
    int seen = module[i] < 0;
    for (int j = 0; j < i && !seen; j++) seen = module[j] == module[i];
    if (seen) continue;
    const sbc_image *image = &images->items[module[i]];
    sbc_puts(&o, listed++ > 0 ? ",{\"name\":\"" : "{\"name\":\"");
    sbc_puts(&o, image->name_json);
    sbc_puts(&o, "\",\"base\":\"");
    sbc_put_hex(&o, image->base, 1);
    if (image->build_id[0] != '\0') {
      sbc_puts(&o, "\",\"build_id\":\"");
      sbc_puts(&o, image->build_id);
      sbc_puts(&o, "\"}");
    } else {
      sbc_puts(&o, "\",\"build_id\":null}");
    }
  }

  sbc_puts(&o, "],\"metadata\":");
  sbc_puts(&o, metadata != NULL ? metadata : "{}");
  sbc_puts(&o, "}");
  sbc_flush(&o);

  int failed = o.failed;
  // A close interrupted by a signal still releases the descriptor on Linux.
  if (close(o.fd) != 0 && errno != EINTR) failed = 1;
  if (failed || rename(tmp_path, json_path) != 0) unlink(tmp_path);
}

// Restores the previous action of sig and hands it the signal with the
// original siginfo (fault address, MTE and MCE codes, sender), delivered as
// this handler returns and before the interrupted code runs again. Asynchronous
// faults (SEGV_MTEAERR, BUS_MCEERR_AO) would not happen again by themselves,
// and abort() or kill() never do.
static void sbc_chain(int sig, siginfo_t *info) {
  for (int i = 0; i < SBC_SIGNAL_COUNT; i++) {
    if (g_signals[i] == sig) sigaction(sig, &g_previous[i], NULL);
  }
#if defined(__linux__) || defined(__ANDROID__)
  if (syscall(SYS_rt_tgsigqueueinfo, getpid(), (pid_t)syscall(SYS_gettid), sig, info) != 0) raise(sig);
#else
  // Darwin has no way to send a siginfo: a fault runs into the previous
  // handler again when this one returns, anything else is raised.
  if (sig == SIGABRT || sig == SIGTRAP || sbc_from_kill(info)) raise(sig);
#endif
}

static void sbc_handle(int sig, siginfo_t *info, void *context) {
  int saved_errno = errno;
  if (atomic_exchange(&g_handling, 1) != 0) {
    // A second signal, on this thread or another: straight to the previous handler.
    sbc_chain(sig, info);
    errno = saved_errno;
    return;
  }
  for (int i = 0; i < 3; i++) {
    int fd = atomic_exchange(&g_spare_fds[i], -1);
    if (fd >= 0) close(fd);
  }
  const char *metadata = atomic_load(&g_metadata_current);
  const sbc_table *images = atomic_load(&g_images_current);
  sbc_test_in_handler(sig);

  sbc_regs regs;
  sbc_regs_from((const ucontext_t *)context, &regs);
  uintptr_t pcs[SBC_MAX_FRAMES];
  int count = sbc_unwind(&regs, pcs);
  sbc_write_report(sig, info, pcs, count, metadata, images);

  sbc_chain(sig, info);
  // Normally the previous handler ends the process. One that recovers (or
  // SIG_IGN) lets it go on: the other signals stay handled and metadata
  // updates resume.
  atomic_store(&g_handling, 0);
  errno = saved_errno;
}
