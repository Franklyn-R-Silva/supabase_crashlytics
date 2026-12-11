// Apple-only parts of the C core, implemented in sbc_images_apple.c.
#ifndef SBC_APPLE_H
#define SBC_APPLE_H

#if defined(__APPLE__)

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Gives every thread that starts from now on its own 64 KiB alternate signal
// stack, freed when the thread exits, so a stack overflow on any thread still
// reaches the handler. Threads already running keep what they have. Safe to
// call more than once; sbc_install calls it.
void sbc_apple_install_thread_altstacks(void);

// Copies the LC_UUID of the Mach-O image whose header is at `header`; returns
// 0 when it has none. For the Swift NSException path, off the signal path.
int sbc_macho_uuid(const void *header, uint8_t uuid[16]);

#ifdef __cplusplus
}
#endif

#endif

#endif
