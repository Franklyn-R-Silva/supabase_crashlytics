// Host tests of the signal handler (src/sbc_crash.c): each case forks a child
// that installs the handler and crashes; the parent checks how the child died
// and the report it left. python3 validates the JSON.

#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif

#include "../../src/sbc_crash.h"

#include <dirent.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/resource.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

// The sanitizers would otherwise take these signals first and exit instead of
// letting the previous (default) handler kill the child.
#define SBC_NO_SANITIZER_HANDLERS \
  "handle_segv=0:handle_sigbus=0:handle_sigfpe=0:handle_sigill=0:handle_abort=0:handle_sigtrap=0"
const char *__asan_default_options(void) { return SBC_NO_SANITIZER_HANDLERS; }
const char *__ubsan_default_options(void) { return SBC_NO_SANITIZER_HANDLERS; }

enum { HOOK_NONE, HOOK_DELAY, HOOK_SECOND_SIGNAL };
static int g_hook = HOOK_NONE;

// Replaces the weak no-op in sbc_crash.c: runs inside the handler.
void sbc_test_in_handler(int sig) {
  (void)sig;
  if (g_hook == HOOK_DELAY) {
    struct timespec ts = {0, 50 * 1000 * 1000};
    nanosleep(&ts, NULL);
  } else if (g_hook == HOOK_SECOND_SIGNAL) {
    raise(SIGBUS);
  }
}

// The frame-pointer walk (SBC_UNWIND_FP) stops inside a libc built without
// frame pointers, before it reaches the caller of abort() or raise().
#ifdef SBC_UNWIND_FP
#define KILL_MODE "any"
#else
#define KILL_MODE "kill"
#endif

static int volatile *volatile g_null;
static volatile int g_sink;

__attribute__((noinline)) static void crash_segv(void) { *g_null = 1; }
__attribute__((noinline)) static void crash_abort(void) { abort(); }
__attribute__((noinline)) static void crash_bus(void) { raise(SIGBUS); }
#if defined(__x86_64__) || defined(__i386__)
__attribute__((noinline)) static void crash_ill(void) { __builtin_trap(); }
__attribute__((noinline)) static void crash_trap(void) { __builtin_debugtrap(); }
__attribute__((noinline)) static void crash_fpe(void) {
  // Both volatile: a constant dividend lets the compiler drop the division.
  volatile int one = 1, zero = 0;
  g_sink = one / zero;
}
#define ILL_MODE "fault"
#define FPE_MODE "fault"
#define TRAP_MODE "fault"
#define ILL_CODE "ILL_ILLOPN at 0x"
#define FPE_CODE "FPE_INTDIV at 0x"
#define TRAP_CODE "SI_KERNEL at 0x"
#else
// Other hosts trap __builtin_trap with SIGTRAP and do not fault on division.
__attribute__((noinline)) static void crash_ill(void) { raise(SIGILL); }
__attribute__((noinline)) static void crash_trap(void) { __builtin_trap(); }
__attribute__((noinline)) static void crash_fpe(void) { raise(SIGFPE); }
#define ILL_MODE KILL_MODE
#define FPE_MODE KILL_MODE
#define TRAP_MODE "fault"
#define ILL_CODE "SI_TKILL"
#define FPE_CODE "SI_TKILL"
#define TRAP_CODE "TRAP_BRKPT at 0x"
#endif

static atomic_uint g_writes;

static void *metadata_writer(void *arg) {
  (void)arg;
  static char buf[8192];
  for (unsigned i = 1;; i++) {
    int n = snprintf(buf, sizeof buf, "{\"n\":%u,\"pad\":\"", i);
    unsigned pad = i % 4000;
    memset(buf + n, 'x', pad);
    snprintf(buf + n + pad, sizeof buf - n - pad, "\",\"m\":%u}", i);
    sbc_set_metadata(buf);
    atomic_store(&g_writes, i);
  }
  return NULL;
}

static void start_metadata_writer(void) {
  pthread_t t;
  pthread_create(&t, NULL, metadata_writer, NULL);
  while (atomic_load(&g_writes) < 2000) sched_yield();
  g_hook = HOOK_DELAY;
}

static void *crash_in_thread(void *arg) {
  (void)arg;
  pthread_setname_np(pthread_self(), "sbc-worker");
  crash_segv();
  return NULL;
}

static void crash_on_worker(void) {
  pthread_t t;
  pthread_create(&t, NULL, crash_in_thread, NULL);
  pthread_join(t, NULL);
}

static void second_signal_during_handler(void) { g_hook = HOOK_SECOND_SIGNAL; }

// What the kernel sends for faults that do not happen again when the handler
// returns: an asynchronous MTE tag check fault, a memory error found later.
static void send_to_self(int sig, int code, int value) {
  siginfo_t si;
  memset(&si, 0, sizeof si);
  si.si_signo = sig;
  si.si_code = code;
  si.si_value.sival_int = value;
  syscall(SYS_rt_tgsigqueueinfo, getpid(), (pid_t)syscall(SYS_gettid), sig, &si);
}

__attribute__((noinline)) static void async_mte_fault(void) {
  send_to_self(SIGSEGV, 8 /* SEGV_MTEAERR */, 0);
  _exit(77);  // the process went on after a fatal signal
}

__attribute__((noinline)) static void async_memory_error(void) {
  send_to_self(SIGBUS, 5 /* BUS_MCEERR_AO */, 0);
  _exit(77);
}

static void use_up_descriptors(void) {
  struct rlimit limit = {64, 64};
  setrlimit(RLIMIT_NOFILE, &limit);
  while (open("/dev/null", O_RDONLY) >= 0) {
  }
}

// A previous SIGBUS handler that recovers, as some libraries' do for a
// truncated mapping: it must get the siginfo that was sent, and the process
// must go on with crashes still reported.
static volatile sig_atomic_t g_recovered;

static void recover_from_sigbus(int sig, siginfo_t *info, void *context) {
  (void)sig;
  (void)context;
  if (info->si_code != SI_QUEUE || info->si_value.sival_int != 4242) _exit(93);
  g_recovered = 1;
}

static void install_recovering_handler(void) {
  struct sigaction sa;
  memset(&sa, 0, sizeof sa);
  sa.sa_sigaction = recover_from_sigbus;
  sa.sa_flags = SA_SIGINFO;
  sigaction(SIGBUS, &sa, NULL);
}

__attribute__((noinline)) static void recovered_then_crash(void) {
  send_to_self(SIGBUS, SI_QUEUE, 4242);
  if (!g_recovered) _exit(94);
  sbc_set_metadata("{\"after\":1}");
  crash_segv();
}

static void install_twice(void) {
  if (sbc_install("/nonexistent/other") != 0) _exit(92);
}

typedef struct {
  const char *name;
  void (*crash)(void);
  void (*setup)(void);
  int die_by;
  const char *exception_type; /* NULL: no report expected */
  const char *message_prefix;
  const char *mode; /* fault: frame 0 in the test binary; kill: some frame there; any */
  const char *thread;
  const char *metadata; /* set before the crash; NULL: never set */
  const char *expected_metadata;
  void (*before_install)(void);
  int reports; /* 0: one, when exception_type is set; else the SIGSEGV one is checked */
} test_case;

static char g_exe[PATH_MAX];
static int g_failures;

static long long now_ms(void) {
  struct timespec ts;
  clock_gettime(CLOCK_REALTIME, &ts);
  return (long long)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static const char g_checker[] =
    "import json, re, sys\n"
    "path, exe, sig, msg, mode, thread, meta, lo, hi = sys.argv[1:]\n"
    "d = json.load(open(path, encoding='utf-8'))\n"
    "def check(ok, what):\n"
    "    if not ok: sys.exit('bad report (%s): %s' % (what, json.dumps(d)[:2000]))\n"
    "check(list(d) == ['v', 'id', 'kind', 'fatal', 'at_ms', 'exception_type', 'message', 'thread',\n"
    "    'stack_trace', 'frames', 'images', 'metadata'], 'keys')\n"
    "check(d['v'] == 1 and d['kind'] == 'signal' and d['fatal'] is True, 'header')\n"
    "check(re.fullmatch(r'[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}', d['id']), 'id')\n"
    "check(path.endswith('/' + d['id'] + '.json'), 'file name')\n"
    "check(int(lo) <= d['at_ms'] <= int(hi), 'at_ms')\n"
    "check(d['exception_type'] == sig, 'exception_type')\n"
    "check(d['message'].startswith(msg), 'message')\n"
    "check(d['thread'] == thread, 'thread')\n"
    "if meta == '@torn':\n"
    "    m = d['metadata']\n"
    "    check(m['n'] == m['m'] and m['pad'] == 'x' * (m['n'] % 4000), 'torn metadata')\n"
    "else:\n"
    "    check(d['metadata'] == json.load(open(meta, encoding='utf-8')), 'metadata')\n"
    "frames, images = d['frames'], {i['name']: i for i in d['images']}\n"
    "check(1 <= len(frames) <= 128, 'frame count')\n"
    "check(len(images) == len(d['images']), 'duplicate images')\n"
    "check(set(images) == {f['module'] for f in frames if f['module']}, 'images of the frames')\n"
    "for i in d['images']:\n"
    "    check(re.fullmatch(r'0x[0-9a-f]+', i['base']), 'base')\n"
    "    check(i['build_id'] is None or re.fullmatch(r'[0-9a-f]{2,64}', i['build_id']), 'build_id')\n"
    "for f in frames:\n"
    "    check(list(f) == ['module', 'address', 'offset', 'symbol', 'file', 'line'], 'frame keys')\n"
    "    check(f['symbol'] is None and f['file'] is None and f['line'] is None, 'symbols')\n"
    "    if f['module'] is None:\n"
    "        check(f['offset'] is None, 'offset without module')\n"
    "    else:\n"
    "        base = int(images[f['module']]['base'], 16)\n"
    "        check(int(f['offset'], 16) == int(f['address'], 16) - base, 'offset')\n"
    "lines = d['stack_trace'].split('\\n')\n"
    "check(len(lines) == len(frames) and lines[0].startswith('#00 pc 0x'), 'stack_trace')\n"
    "ours = [f for f in frames if f['module'] == exe]\n"
    "if mode == 'fault':\n"
    "    check(frames[0]['module'] == exe and len(ours) >= 2, 'frames in the test binary')\n"
    "elif mode == 'kill':\n"
    "    check(len(ours) >= 1, 'a frame in the test binary')\n";

static int run_checker(const char *root, const char *path, const test_case *c, long long lo, long long hi) {
  char los[32], his[32], expected[PATH_MAX];
  snprintf(los, sizeof los, "%lld", lo);
  snprintf(his, sizeof his, "%lld", hi);
  // Through a file: the largest metadata does not fit in one argument.
  snprintf(expected, sizeof expected, "%s/expected.json", root);
  if (c->expected_metadata[0] == '@') {
    snprintf(expected, sizeof expected, "%s", c->expected_metadata);
  } else {
    FILE *f = fopen(expected, "w");
    if (f == NULL) return 0;
    fputs(c->expected_metadata, f);
    fclose(f);
  }
  pid_t pid = fork();
  if (pid == 0) {
    execlp("python3", "python3", "-I", "-c", g_checker, path, g_exe, c->exception_type, c->message_prefix, c->mode,
           c->thread, expected, los, his, (char *)NULL);
    _exit(127);
  }
  int status;
  waitpid(pid, &status, 0);
  return WIFEXITED(status) && WEXITSTATUS(status) == 0;
}

#define FAIL(...)                       \
  do {                                  \
    fprintf(stderr, "FAIL %s: ", c->name); \
    fprintf(stderr, __VA_ARGS__);       \
    fprintf(stderr, "\n");              \
    g_failures++;                       \
    goto done;                          \
  } while (0)

static void run_case(const test_case *c) {
  char root[] = "/tmp/sbc_crash_testXXXXXX";
  if (mkdtemp(root) == NULL) {
    perror("mkdtemp");
    exit(2);
  }
  // Nested, so sbc_install has to create the parents.
  char dir[PATH_MAX];
  snprintf(dir, sizeof dir, "%s/files/supabase_crashlytics/reports", root);

  long long lo = now_ms();
  pid_t pid = fork();
  if (pid == 0) {
    if (c->before_install != NULL) c->before_install();
    if (sbc_install(dir) != 0) _exit(90);
    if (c->metadata != NULL) sbc_set_metadata(c->metadata);
    if (c->setup != NULL) c->setup();
    prctl(PR_SET_DUMPABLE, 0, 0, 0, 0);  // no core files from the expected crashes
    c->crash();
    _exit(91);
  }
  int status;
  waitpid(pid, &status, 0);
  long long hi = now_ms();

  if (!WIFSIGNALED(status)) FAIL("child exited with %d instead of a signal", WEXITSTATUS(status));
  if (WTERMSIG(status) != c->die_by) FAIL("child died of signal %d, expected %d", WTERMSIG(status), c->die_by);

  DIR *d = opendir(dir);
  if (d == NULL) FAIL("no reports directory");
  int json = 0, other = 0;
  char path[PATH_MAX * 2] = "";
  struct dirent *e;
  while ((e = readdir(d)) != NULL) {
    if (e->d_name[0] == '.') continue;
    size_t n = strlen(e->d_name);
    if (n > 5 && strcmp(e->d_name + n - 5, ".json") == 0) {
      char candidate[PATH_MAX * 2], head[512] = "";
      snprintf(candidate, sizeof candidate, "%s/%s", dir, e->d_name);
      FILE *f = fopen(candidate, "r");
      if (f != NULL) {
        size_t got = fread(head, 1, sizeof head - 1, f);
        head[got] = '\0';
        fclose(f);
      }
      if (c->reports < 2 || strstr(head, "\"exception_type\":\"SIGSEGV\"") != NULL) {
        snprintf(path, sizeof path, "%s", candidate);
      }
      json++;
    } else {
      other++;
    }
  }
  closedir(d);
  if (other != 0) FAIL("%d files other than reports (a .tmp left behind?)", other);
  if (c->exception_type == NULL) {
    if (json != 0) FAIL("a report from the second signal");
  } else {
    int expected = c->reports > 0 ? c->reports : 1;
    if (json != expected) FAIL("%d reports instead of %d", json, expected);
    if (!run_checker(root, path, c, lo, hi)) FAIL("report check");
  }
  printf("ok   %s\n", c->name);

done:;
  char cmd[PATH_MAX + 16];
  snprintf(cmd, sizeof cmd, "rm -rf '%s'", root);
  if (system(cmd) != 0) fprintf(stderr, "could not remove %s\n", root);
}

int main(void) {
  ssize_t n = readlink("/proc/self/exe", g_exe, sizeof g_exe - 1);
  if (n <= 0) return 2;
  g_exe[n] = '\0';

  // 1 MiB - 1 bytes: the largest metadata kept whole.
  static char big[1024 * 1024];
  memset(big, 'y', sizeof big);
  memcpy(big, "{\"k\":\"", 6);
  memcpy(big + sizeof big - 3, "\"}", 3);
  static char too_big[1200 * 1024];
  memset(too_big, 'z', sizeof too_big);
  memcpy(too_big, "{\"k\":\"", 6);
  memcpy(too_big + sizeof too_big - 3, "\"}", 3);

  const char *meta = "{\"install_id\":\"8f1c\",\"session_id\":null,\"keys\":{\"screen\":\"cart \\\"x\\\"\"},"
                     "\"logs\":[{\"at\":\"t\",\"message\":\"\\u00e9 \xc3\xa9\"}]}";
  const test_case cases[] = {
      {"SIGSEGV from a null write", crash_segv, NULL, SIGSEGV, "SIGSEGV", "SEGV_MAPERR at 0x0000000000000000",
       "fault", "main", meta, meta, NULL, 0},
      {"SIGABRT from abort()", crash_abort, NULL, SIGABRT, "SIGABRT", "SI_TKILL", KILL_MODE, "main", meta, meta, NULL, 0},
      {"SIGILL", crash_ill, NULL, SIGILL, "SIGILL", ILL_CODE, ILL_MODE, "main", meta, meta, NULL, 0},
      {"SIGFPE from a division by zero", crash_fpe, NULL, SIGFPE, "SIGFPE", FPE_CODE, FPE_MODE, "main", meta, meta, NULL, 0},
      {"SIGBUS from raise()", crash_bus, NULL, SIGBUS, "SIGBUS", "SI_TKILL", KILL_MODE, "main", meta, meta, NULL, 0},
      {"SIGTRAP", crash_trap, NULL, SIGTRAP, "SIGTRAP", TRAP_CODE, TRAP_MODE, "main", meta, meta, NULL, 0},
      {"a crash on another thread", crash_on_worker, NULL, SIGSEGV, "SIGSEGV", "SEGV_MAPERR", "fault",
       "sbc-worker", meta, meta, NULL, 0},
      {"metadata rewritten by another thread while crashing", crash_segv, start_metadata_writer, SIGSEGV, "SIGSEGV",
       "SEGV_MAPERR", "fault", "main", "{}", "@torn", NULL, 0},
      {"a second signal during the handler", crash_segv, second_signal_during_handler, SIGBUS, NULL, NULL, NULL,
       NULL, meta, meta, NULL, 0},
      {"metadata at the size cap", crash_segv, NULL, SIGSEGV, "SIGSEGV", "SEGV_MAPERR", "fault", "main", big, big, NULL, 0},
      {"metadata over the size cap", crash_segv, NULL, SIGSEGV, "SIGSEGV", "SEGV_MAPERR", "fault", "main", too_big,
       "{\"truncated\": true}", NULL, 0},
      {"sbc_install twice, metadata never set", crash_segv, install_twice, SIGSEGV, "SIGSEGV", "SEGV_MAPERR",
       "fault", "main", NULL, "{}", NULL, 0},
      {"an asynchronous MTE fault is passed on", async_mte_fault, NULL, SIGSEGV, "SIGSEGV",
       "SEGV_MTEAERR at 0x0000000000000000", KILL_MODE, "main", meta, meta, NULL, 0},
      {"an asynchronous memory error is passed on", async_memory_error, NULL, SIGBUS, "SIGBUS",
       "BUS_MCEERR_AO at 0x0000000000000000", KILL_MODE, "main", meta, meta, NULL, 0},
      {"abort() with every descriptor in use", crash_abort, use_up_descriptors, SIGABRT, "SIGABRT", "SI_TKILL",
       KILL_MODE, "main", meta, meta, NULL, 0},
      {"a previous handler that recovers, then a crash", recovered_then_crash, NULL, SIGSEGV, "SIGSEGV",
       "SEGV_MAPERR", "fault", "main", meta, "{\"after\": 1}", install_recovering_handler, 2},
  };
  for (size_t i = 0; i < sizeof cases / sizeof cases[0]; i++) run_case(&cases[i]);

  const char *c_name = "sbc_install refuses a bad directory";
  if (sbc_install(NULL) != -1 || sbc_install("") != -1 || sbc_install("/proc/self/exe/reports") != -1) {
    fprintf(stderr, "FAIL %s\n", c_name);
    g_failures++;
  } else {
    printf("ok   %s\n", c_name);
  }

  if (g_failures != 0) {
    fprintf(stderr, "%d failed\n", g_failures);
    return 1;
  }
  printf("all passed\n");
  return 0;
}
