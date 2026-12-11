/* The C functions the Swift side calls. */
#ifndef SUPABASE_CRASHLYTICS_NATIVE_H
#define SUPABASE_CRASHLYTICS_NATIVE_H

#include <stdint.h>

/* From src/sbc_crash.h, repeated here because neither SwiftPM nor CocoaPods
   exports a header from outside the package root. sbc_crash_forwarder.c
   includes both, so a prototype that drifts fails the build. */
int sbc_install(const char *reports_dir);
void sbc_set_metadata(const char *json);
void sbc_refresh_images(void);

/* From src/sbc_apple.h (sbc_images_apple_forwarder.c checks it the same
   way): copies the LC_UUID of the Mach-O image whose header is at `header`;
   returns 0 when it has none. */
int sbc_macho_uuid(const void *header, uint8_t uuid[16]);

#endif
