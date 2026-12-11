// The loaded modules, captured off the signal path for sbc_crash.c, which is
// the only caller. sbc_images_linux.c and sbc_images_apple.c implement it.
#ifndef SBC_IMAGES_H
#define SBC_IMAGES_H

#include <stdint.h>

typedef struct {
  uintptr_t base;            /* load address */
  uintptr_t end;             /* base + size of the mapped text */
  char name_json[512];       /* full module path as the loader reports it, JSON-escaped, NUL-terminated */
  char build_id[65];         /* lowercase hex GNU build ID or Mach-O UUID without dashes, "" if none */
} sbc_image;

/* Fills out[0..max) with the loaded modules; returns how many. Called off the signal path only. */
int sbc_images_snapshot(sbc_image *out, int max);

#endif
