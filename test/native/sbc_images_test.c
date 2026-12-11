// Host tests of the module table (src/sbc_images_linux.c).

#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif

#include "../../src/sbc_images.h"

#include <dlfcn.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

#define MAX 1024
static sbc_image g_images[MAX];
static int g_failures;

#define CHECK(ok, ...)                \
  do {                                \
    if (!(ok)) {                      \
      fprintf(stderr, "FAIL: ");      \
      fprintf(stderr, __VA_ARGS__);   \
      fprintf(stderr, "\n");          \
      g_failures++;                   \
    }                                 \
  } while (0)

static const sbc_image *find(int count, uintptr_t address) {
  for (int i = 0; i < count; i++) {
    if (address >= g_images[i].base && address < g_images[i].end) return &g_images[i];
  }
  return NULL;
}

static int is_hex(const char *s, size_t n) {
  if (strlen(s) != n) return 0;
  for (size_t i = 0; i < n; i++) {
    if (!((s[i] >= '0' && s[i] <= '9') || (s[i] >= 'a' && s[i] <= 'f'))) return 0;
  }
  return 1;
}

int main(void) {
  char exe[PATH_MAX];
  ssize_t n = readlink("/proc/self/exe", exe, sizeof exe - 1);
  if (n <= 0) return 2;
  exe[n] = '\0';

  int count = sbc_images_snapshot(g_images, MAX);
  CHECK(count > 2 && count < MAX, "%d modules", count);

  const sbc_image *self = find(count, (uintptr_t)&main);
  CHECK(self != NULL, "main is in no module");
  if (self != NULL) {
    CHECK(strcmp(self->name_json, exe) == 0, "test binary named %s", self->name_json);
    CHECK(self->build_id[0] == '\0' || is_hex(self->build_id, strlen(self->build_id)), "build id %s",
          self->build_id);
  }

  // &printf can be a stub in the test binary; libc's own symbol is not.
  void *libc_handle = dlopen("libc.so.6", RTLD_NOW | RTLD_NOLOAD);
  void *libc_printf = libc_handle != NULL ? dlsym(libc_handle, "printf") : NULL;
  Dl_info info;
  if (libc_printf == NULL || dladdr(libc_printf, &info) == 0) {
    fprintf(stderr, "FAIL: libc.so.6 not found\n");
    return 1;
  }
  const sbc_image *libc = find(count, (uintptr_t)libc_printf);
  CHECK(libc != NULL && libc != self && is_hex(libc->build_id, 40), "libc has no SHA-1 build id");

  CHECK(sbc_images_snapshot(g_images, 1) == 1, "max 1");
  CHECK(sbc_images_snapshot(g_images, 0) == 0, "max 0");

  // Paths that need escaping, and paths too long for name_json, cut before
  // the UTF-8 sequence or escape that does not fit.
  char root[] = "/tmp/sbc_images_testXXXXXX";
  CHECK(mkdtemp(root) != NULL, "mkdtemp");
  char libm[PATH_MAX];
  snprintf(libm, sizeof libm, "%s", info.dli_fname);
  snprintf(strrchr(libm, '/') + 1, sizeof libm - (size_t)(strrchr(libm, '/') + 1 - libm), "libm.so.6");
  char a254[255], e127[255], q127[128];
  memset(a254, 'a', 254);
  a254[254] = '\0';
  for (int i = 0; i < 127; i++) memcpy(e127 + 2 * i, "\xc3\xa9", 2);
  e127[254] = '\0';
  memset(q127, '"', 127);
  q127[127] = '\0';
  // 26 + 1 + 254 + 1 = 282 bytes before the last directory and 229 left in
  // name_json: 114 two-byte sequences fit, the 115th does not.
  char e114[229], q114[229];
  memcpy(e114, e127, 228);
  e114[228] = '\0';
  for (int i = 0; i < 114; i++) memcpy(q114 + 2 * i, "\\\"", 2);
  q114[228] = '\0';
  struct {
    char path[PATH_MAX];
    char expected[PATH_MAX];
  } cases[3];
  snprintf(cases[0].path, PATH_MAX, "%s/a\"b\\c\t\xc3\xa9\xff", root);
  snprintf(cases[0].expected, PATH_MAX, "%s/a\\\"b\\\\c\\u0009\xc3\xa9?/libcopy.so", root);
  snprintf(cases[1].path, PATH_MAX, "%s/%s/%s", root, a254, e127);
  snprintf(cases[1].expected, PATH_MAX, "%s/%s/%s", root, a254, e114);
  snprintf(cases[2].path, PATH_MAX, "%s/%s/%s", root, a254, q127);
  snprintf(cases[2].expected, PATH_MAX, "%s/%s/%s", root, a254, q114);
  for (int c = 0; c < 3; c++) {
    char copy[PATH_MAX];
    snprintf(copy, sizeof copy, "%s/libcopy.so", cases[c].path);
    pid_t pid = fork();
    if (pid == 0) {
      // Paths as arguments, so the shell never parses the quotes in them.
      execl("/bin/sh", "sh", "-c", "mkdir -p \"$0\" && cp \"$1\" \"$2\"", cases[c].path, libm, copy, (char *)NULL);
      _exit(127);
    }
    int status;
    waitpid(pid, &status, 0);
    CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 0, "copy to %s", copy);
    void *handle = dlopen(copy, RTLD_NOW | RTLD_LOCAL);
    CHECK(handle != NULL, "dlopen %s: %s", copy, dlerror());
    if (handle == NULL) continue;
    count = sbc_images_snapshot(g_images, MAX);
    int found = 0;
    for (int i = 0; i < count; i++) found |= strcmp(g_images[i].name_json, cases[c].expected) == 0;
    CHECK(found, "no module named %s", cases[c].expected);
    dlclose(handle);
  }
  char cmd[PATH_MAX];
  snprintf(cmd, sizeof cmd, "rm -rf '%s'", root);
  CHECK(system(cmd) == 0, "rm");

  if (g_failures != 0) {
    fprintf(stderr, "%d failed\n", g_failures);
    return 1;
  }
  printf("all passed\n");
  return 0;
}
