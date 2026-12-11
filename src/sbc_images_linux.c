// The module table of sbc_images.h for Linux and Android: dl_iterate_phdr for
// the mapped ranges, the PT_NOTE segments for the GNU build ID.
#if defined(__linux__) || defined(__ANDROID__)

#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif

#include "sbc_images.h"

#include <elf.h>
#include <link.h>
#include <string.h>
#include <unistd.h>

#ifndef NT_GNU_BUILD_ID
#define NT_GNU_BUILD_ID 3
#endif

typedef struct {
  sbc_image *out;
  int max;
  int count;
} sbc_snapshot_ctx;

// The length of the UTF-8 sequence at s, or 0 if it is not one.
static size_t sbc_utf8_length(const unsigned char *s) {
  size_t n = s[0] >= 0xc2 && s[0] <= 0xdf ? 2 : s[0] >= 0xe0 && s[0] <= 0xef ? 3 : s[0] >= 0xf0 && s[0] <= 0xf4 ? 4 : 0;
  for (size_t i = 1; i < n; i++) {
    if ((s[i] & 0xc0) != 0x80) return 0;
  }
  return n;
}

// Escapes path into dst as the inside of a JSON string, so the handler copies
// it as is. A path too long is cut before the escape or UTF-8 sequence that
// does not fit; bytes that are not UTF-8 become '?'.
static void sbc_escape_path(char *dst, size_t cap, const char *path) {
  static const char hex[] = "0123456789abcdef";
  const unsigned char *s = (const unsigned char *)path;
  size_t out = 0;
  while (*s != '\0') {
    unsigned char piece[6];
    size_t used = 1, n = 1;
    if (*s == '"' || *s == '\\') {
      piece[0] = '\\';
      piece[1] = *s;
      n = 2;
    } else if (*s < 0x20) {
      memcpy(piece, "\\u00", 4);
      piece[4] = (unsigned char)hex[*s >> 4];
      piece[5] = (unsigned char)hex[*s & 15];
      n = 6;
    } else if (*s < 0x80) {
      piece[0] = *s;
    } else if ((used = n = sbc_utf8_length(s)) != 0) {
      memcpy(piece, s, n);
    } else {
      piece[0] = '?';
      used = n = 1;
    }
    if (out + n >= cap) break;
    memcpy(dst + out, piece, n);
    out += n;
    s += used;
  }
  dst[out] = '\0';
}

static int sbc_readable(const struct dl_phdr_info *info, ElfW(Addr) start, ElfW(Addr) size) {
  for (int i = 0; i < info->dlpi_phnum; i++) {
    const ElfW(Phdr) *ph = &info->dlpi_phdr[i];
    if (ph->p_type == PT_LOAD && (ph->p_flags & PF_R) && start >= ph->p_vaddr &&
        start + size <= ph->p_vaddr + ph->p_memsz) {
      return 1;
    }
  }
  return 0;
}

static void sbc_read_build_id(const struct dl_phdr_info *info, char *out) {
  static const char hex[] = "0123456789abcdef";
  out[0] = '\0';
  for (int i = 0; i < info->dlpi_phnum; i++) {
    const ElfW(Phdr) *ph = &info->dlpi_phdr[i];
    // A note outside every readable PT_LOAD is not mapped, and reading it here
    // would crash the app at start.
    if (ph->p_type != PT_NOTE || !sbc_readable(info, ph->p_vaddr, ph->p_memsz)) continue;
    const unsigned char *p = (const unsigned char *)(info->dlpi_addr + ph->p_vaddr);
    const unsigned char *end = p + ph->p_memsz;
    while ((size_t)(end - p) >= sizeof(ElfW(Nhdr))) {
      ElfW(Nhdr) nh;
      memcpy(&nh, p, sizeof nh);
      size_t name_size = (nh.n_namesz + 3u) & ~(size_t)3u;
      size_t desc_size = (nh.n_descsz + 3u) & ~(size_t)3u;
      const unsigned char *name = p + sizeof nh;
      const unsigned char *desc = name + name_size;
      if (name_size > (size_t)(end - name) || desc_size > (size_t)(end - desc)) break;
      if (nh.n_type == NT_GNU_BUILD_ID && nh.n_namesz == 4 && memcmp(name, "GNU", 4) == 0) {
        size_t n = nh.n_descsz > 32 ? 32 : nh.n_descsz;
        for (size_t j = 0; j < n; j++) {
          out[2 * j] = hex[desc[j] >> 4];
          out[2 * j + 1] = hex[desc[j] & 15];
        }
        out[2 * n] = '\0';
        return;
      }
      p = desc + desc_size;
    }
  }
}

static int sbc_snapshot_one(struct dl_phdr_info *info, size_t size, void *data) {
  (void)size;
  sbc_snapshot_ctx *ctx = data;
  if (ctx->count >= ctx->max) return 1;
  ElfW(Addr) lo = (ElfW(Addr))-1, hi = 0;
  for (int i = 0; i < info->dlpi_phnum; i++) {
    const ElfW(Phdr) *ph = &info->dlpi_phdr[i];
    if (ph->p_type != PT_LOAD) continue;
    if (ph->p_vaddr < lo) lo = ph->p_vaddr;
    if (ph->p_vaddr + ph->p_memsz > hi) hi = ph->p_vaddr + ph->p_memsz;
  }
  if (hi == 0) return 0;

  sbc_image *image = &ctx->out[ctx->count];
  // The first PT_LOAD of every Android library and PIE starts at 0, so
  // pc - base is the ELF address llvm-symbolizer takes.
  image->base = info->dlpi_addr + lo;
  image->end = info->dlpi_addr + hi;
  const char *path = info->dlpi_name;
  char exe[512];
  if (path == NULL || path[0] == '\0') {
    // glibc leaves the main program's name empty.
    ssize_t n = readlink("/proc/self/exe", exe, sizeof exe - 1);
    exe[n > 0 ? n : 0] = '\0';
    path = exe;
  }
  sbc_escape_path(image->name_json, sizeof image->name_json, path);
  sbc_read_build_id(info, image->build_id);
  ctx->count++;
  return 0;
}

int sbc_images_snapshot(sbc_image *out, int max) {
  sbc_snapshot_ctx ctx = {out, max, 0};
  if (max > 0) dl_iterate_phdr(sbc_snapshot_one, &ctx);
  return ctx.count;
}

#endif
