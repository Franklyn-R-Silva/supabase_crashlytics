/*
 * Tests of src/sbc_images_apple.c, run on the macOS host, whose dyld is the
 * same as iOS's:
 *   clang -std=c11 -Wall -Wextra -Werror -o "$TMPDIR/images_test" ios/Tests/sbc_images_apple_test.c
 *   "$TMPDIR/images_test"
 * Run it by absolute path: that is the path dyld reports for it.
 * The source is included to reach its static helpers.
 */
#include "../../src/sbc_images_apple.c"

#include <stdio.h>

static int failures = 0;

#define CHECK(condition)                                         \
  do {                                                           \
    if (!(condition)) {                                          \
      fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #condition); \
      failures++;                                                \
    }                                                            \
  } while (0)

/* A 64-bit Mach-O header followed by an LC_UUID and a __TEXT segment. */
static union {
  uint64_t align;
  uint8_t bytes[sizeof(struct mach_header_64) + sizeof(struct uuid_command) +
                sizeof(struct segment_command_64)];
} image;

static void build_image(void) {
  struct mach_header_64 header = {0};
  struct uuid_command uuid = {0};
  struct segment_command_64 text = {0};
  int i;

  header.magic = MH_MAGIC_64;
  header.ncmds = 2;
  header.sizeofcmds = sizeof uuid + sizeof text;
  uuid.cmd = LC_UUID;
  uuid.cmdsize = sizeof uuid;
  for (i = 0; i < 16; i++) uuid.uuid[i] = (uint8_t)(0xa0 + i);
  text.cmd = LC_SEGMENT_64;
  text.cmdsize = sizeof text;
  strcpy(text.segname, SEG_TEXT);
  text.vmsize = 0x4000;
  memcpy(image.bytes, &header, sizeof header);
  memcpy(image.bytes + sizeof header, &uuid, sizeof uuid);
  memcpy(image.bytes + sizeof header + sizeof uuid, &text, sizeof text);
}

static void test_macho_read(void) {
  uint8_t uuid[16];
  uint64_t size;
  struct mach_header_64 *header = (struct mach_header_64 *)image.bytes;

  build_image();
  CHECK(sbc_macho_read((const struct mach_header *)image.bytes, uuid, &size) == 1);
  CHECK(uuid[0] == 0xa0 && uuid[15] == 0xaf);
  CHECK(size == 0x4000);

  /* A load command of size 0 would loop forever: the walk stops instead. */
  ((struct load_command *)(image.bytes + sizeof *header))->cmdsize = 0;
  CHECK(sbc_macho_read((const struct mach_header *)image.bytes, uuid, &size) == 0);

  build_image();
  header->magic = MH_MAGIC;
  CHECK(sbc_macho_read((const struct mach_header *)image.bytes, uuid, &size) == 0);
  CHECK(sbc_macho_uuid(NULL, uuid) == 0);
}

static void test_json_escape(void) {
  char out[512];

  sbc_json_escape("/usr/lib/libobjc.A.dylib", out, sizeof out);
  CHECK(strcmp(out, "/usr/lib/libobjc.A.dylib") == 0);
  sbc_json_escape("/x/a\"b\\c\x01", out, sizeof out);
  CHECK(strcmp(out, "/x/a\\\"b\\\\c\\u0001") == 0);

  /* Cut before an escape that does not fit, and never inside one. */
  sbc_json_escape("/ab\"", out, 5);
  CHECK(strcmp(out, "/ab") == 0);
  /* Cut before a multibyte character that does not fit, not inside it. */
  sbc_json_escape("/a\xc3\xa9", out, 4);
  CHECK(strcmp(out, "/a") == 0);
  sbc_json_escape("/a\xc3\xa9", out, 5);
  CHECK(strcmp(out, "/a\xc3\xa9") == 0);
}

static void test_snapshot(const char *argv0) {
  static sbc_image images[1024];
  uintptr_t code = (uintptr_t)&test_snapshot;
  const char *slash = strrchr(argv0, '/');
  const char *name = slash != NULL ? slash + 1 : argv0;
  int count = sbc_images_snapshot(images, 1024);
  int found = 0;
  int i;

  CHECK(count > 1);
  for (i = 0; i < count; i++) {
    size_t id_length = strlen(images[i].build_id);
    CHECK(images[i].base < images[i].end);
    CHECK(id_length == 0 || id_length == 32);
    if (images[i].base <= code && code < images[i].end) {
      uint8_t uuid[16];
      char hex[33];
      int j;
      size_t length = strlen(images[i].name_json);
      found++;
      /* The full path dyld reports, which ends with the executable's name. */
      CHECK(images[i].name_json[0] == '/');
      CHECK(length > strlen(name) &&
            strcmp(images[i].name_json + length - strlen(name), name) == 0 &&
            images[i].name_json[length - strlen(name) - 1] == '/');
      CHECK(sbc_macho_uuid((const void *)images[i].base, uuid) == 1);
      for (j = 0; j < 16; j++) snprintf(hex + 2 * j, 3, "%02x", uuid[j]);
      CHECK(strcmp(images[i].build_id, hex) == 0);
    }
  }
  CHECK(found == 1);

  CHECK(sbc_images_snapshot(images, 1) == 1);
  CHECK(sbc_images_snapshot(images, 0) == 0);
}

static int earlier_hook_starts = 0;

static void earlier_hook(unsigned int event, pthread_t thread, void *addr,
                         size_t size) {
  (void)thread;
  (void)addr;
  (void)size;
  if (event == PTHREAD_INTROSPECTION_THREAD_START) earlier_hook_starts++;
}

static void *check_altstack(void *unused) {
  stack_t current;
  (void)unused;
  CHECK(sigaltstack(NULL, &current) == 0);
  CHECK((current.ss_flags & SS_DISABLE) == 0);
  CHECK(current.ss_size == SBC_THREAD_ALTSTACK_SIZE);
  CHECK(current.ss_sp != NULL &&
        pthread_getspecific(sbc_altstack_key) == current.ss_sp);
  return NULL;
}

static void test_thread_altstacks(void) {
  pthread_t thread;

  (void)pthread_introspection_hook_install(earlier_hook);
  sbc_apple_install_thread_altstacks();
  /* A second install that chained to itself would recurse at thread start. */
  sbc_apple_install_thread_altstacks();
  CHECK(pthread_create(&thread, NULL, check_altstack, NULL) == 0);
  CHECK(pthread_join(thread, NULL) == 0);
  CHECK(earlier_hook_starts >= 1);
}

int main(int argc, char **argv) {
  (void)argc;
  test_macho_read();
  test_json_escape();
  test_snapshot(argv[0]);
  test_thread_altstacks();
  if (failures == 0) printf("sbc_images_apple: all tests passed\n");
  return failures == 0 ? 0 : 1;
}
