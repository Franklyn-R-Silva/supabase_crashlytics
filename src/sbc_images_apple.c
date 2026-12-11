/*
 * The Apple side of the module table (sbc_images.h): dyld's loaded images by
 * full path, with the Mach-O LC_UUID as their build ID. Runs off the signal
 * path only. Also the per-thread alternate signal stacks of sbc_apple.h.
 *
 * Images loaded after the last snapshot are picked up by the next
 * sbc_refresh_images(), which the Swift side calls on every setMetadata.
 * There is no _dyld_register_func_for_add_image callback: it runs under
 * dyld's lock once per image already loaded and again for every later one,
 * so re-snapshotting from it would be quadratic at start and calls back into
 * dyld from inside dyld. Every image of a Flutter app (Runner, Flutter, App,
 * the plugin frameworks) is loaded before any Dart code runs, so it is already
 * in the first snapshot, which sbc_install takes when Dart calls initialize.
 */
#if defined(__APPLE__)

#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <pthread.h>
#include <pthread/introspection.h>
#include <signal.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "sbc_apple.h"
#include "sbc_images.h"

static const char sbc_hex_digits[] = "0123456789abcdef";

/* Reads LC_UUID and the size of __TEXT from a 64-bit Mach-O image mapped at
   `header`. Returns 1 when the image has a UUID. */
static int sbc_macho_read(const struct mach_header *header, uint8_t uuid[16],
                          uint64_t *text_size) {
  const struct mach_header_64 *header64 = (const struct mach_header_64 *)header;
  const uint8_t *cursor;
  const uint8_t *end;
  int found = 0;
  uint32_t i;

  *text_size = 0;
  if (header == NULL || header->magic != MH_MAGIC_64) return 0;
  cursor = (const uint8_t *)(header64 + 1);
  end = cursor + header64->sizeofcmds;
  for (i = 0; i < header64->ncmds; i++) {
    const struct load_command *command = (const struct load_command *)cursor;
    if (command->cmdsize < sizeof *command ||
        command->cmdsize > (size_t)(end - cursor)) {
      break;
    }
    if (command->cmd == LC_UUID &&
        command->cmdsize >= sizeof(struct uuid_command)) {
      memcpy(uuid, ((const struct uuid_command *)cursor)->uuid, 16);
      found = 1;
    } else if (command->cmd == LC_SEGMENT_64 &&
               command->cmdsize >= sizeof(struct segment_command_64)) {
      const struct segment_command_64 *segment =
          (const struct segment_command_64 *)cursor;
      if (strncmp(segment->segname, SEG_TEXT, sizeof segment->segname) == 0) {
        *text_size = segment->vmsize;
      }
    }
    cursor += command->cmdsize;
  }
  return found;
}

/* Writes `text` JSON-escaped into out[cap]. Text that does not fit is cut
   before an escape or a multibyte character, so the report stays valid JSON
   and valid UTF-8. */
static void sbc_json_escape(const char *text, char *out, size_t cap) {
  const unsigned char *p = (const unsigned char *)text;
  size_t n = 0;

  for (; *p != '\0'; p++) {
    char escaped[6];
    size_t length = 0;
    if (*p == '"' || *p == '\\') {
      escaped[length++] = '\\';
      escaped[length++] = (char)*p;
    } else if (*p < 0x20) {
      escaped[length++] = '\\';
      escaped[length++] = 'u';
      escaped[length++] = '0';
      escaped[length++] = '0';
      escaped[length++] = sbc_hex_digits[*p >> 4];
      escaped[length++] = sbc_hex_digits[*p & 15];
    } else {
      escaped[length++] = (char)*p;
    }
    if (n + length >= cap) {
      if ((*p & 0xC0) == 0x80) {
        while (n > 0 && ((unsigned char)out[n - 1] & 0xC0) == 0x80) n--;
        if (n > 0) n--;
      }
      break;
    }
    memcpy(out + n, escaped, length);
    n += length;
  }
  out[n] = '\0';
}

int sbc_images_snapshot(sbc_image *out, int max) {
  int n = 0;
  uint32_t i;

  /* The count is read on every step because dyld can add images meanwhile;
     an index that went past the end returns NULL and is skipped. */
  for (i = 0; i < _dyld_image_count() && n < max; i++) {
    const struct mach_header *header = _dyld_get_image_header(i);
    const char *path = _dyld_get_image_name(i);
    sbc_image *image = &out[n];
    uint8_t uuid[16];
    uint64_t text_size;
    int j;

    if (header == NULL || path == NULL) continue;
    /* The header is the first byte of __TEXT, so it already is the load
       address: no _dyld_get_image_vmaddr_slide arithmetic is needed. */
    image->base = (uintptr_t)header;
    image->build_id[0] = '\0';
    if (sbc_macho_read(header, uuid, &text_size)) {
      for (j = 0; j < 16; j++) {
        image->build_id[2 * j] = sbc_hex_digits[uuid[j] >> 4];
        image->build_id[2 * j + 1] = sbc_hex_digits[uuid[j] & 15];
      }
      image->build_id[32] = '\0';
    }
    image->end = image->base + (uintptr_t)text_size;
    sbc_json_escape(path, image->name_json, sizeof image->name_json);
    n++;
  }
  return n;
}

int sbc_macho_uuid(const void *header, uint8_t uuid[16]) {
  uint64_t text_size;
  return sbc_macho_read((const struct mach_header *)header, uuid, &text_size);
}

/* Alternate stacks for every thread: sigaltstack only ever applies to the
   calling thread, so each new thread sets its own as it starts. */
#define SBC_THREAD_ALTSTACK_SIZE (64 * 1024)

static pthread_once_t sbc_altstack_once = PTHREAD_ONCE_INIT;
static pthread_key_t sbc_altstack_key;
static pthread_introspection_hook_t sbc_previous_thread_hook;

/* The key's destructor, run on the exiting thread. A stack that cannot be
   switched off is left allocated rather than freed while still in use. */
static void sbc_free_altstack(void *stack) {
  stack_t current;
  if (sigaltstack(NULL, &current) != 0) return;
  if (current.ss_sp == stack && (current.ss_flags & SS_DISABLE) == 0) {
    stack_t off;
    memset(&off, 0, sizeof off);
    off.ss_flags = SS_DISABLE;
    if (sigaltstack(&off, NULL) != 0) return;
  }
  free(stack);
}

static void sbc_thread_hook(unsigned int event, pthread_t thread, void *addr,
                            size_t size) {
  stack_t current;
  /* THREAD_START runs on the new thread itself, before its start routine. */
  if (event == PTHREAD_INTROSPECTION_THREAD_START &&
      sigaltstack(NULL, &current) == 0 &&
      (current.ss_flags & SS_DISABLE) != 0) {
    stack_t stack;
    memset(&stack, 0, sizeof stack);
    stack.ss_sp = malloc(SBC_THREAD_ALTSTACK_SIZE);
    stack.ss_size = SBC_THREAD_ALTSTACK_SIZE;
    if (stack.ss_sp != NULL && sigaltstack(&stack, NULL) == 0) {
      if (pthread_setspecific(sbc_altstack_key, stack.ss_sp) != 0) {
        sbc_free_altstack(stack.ss_sp);
      }
    } else {
      free(stack.ss_sp);
    }
  }
  if (sbc_previous_thread_hook != NULL) {
    sbc_previous_thread_hook(event, thread, addr, size);
  }
}

static void sbc_install_thread_hook(void) {
  if (pthread_key_create(&sbc_altstack_key, sbc_free_altstack) == 0) {
    sbc_previous_thread_hook = pthread_introspection_hook_install(sbc_thread_hook);
  }
}

void sbc_apple_install_thread_altstacks(void) {
  pthread_once(&sbc_altstack_once, sbc_install_thread_hook);
}

#else
/* ISO C refuses an empty translation unit, and Android may build every src/ file. */
typedef int sbc_images_apple_unused;
#endif
