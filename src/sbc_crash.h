// The native crash handler of docs/contract.md section 5.2, shared by Android
// and iOS. A fatal signal is written as a report file of section 5.1 into the
// reports directory, and the previous handler then gets the signal with its
// original siginfo, as if this one were not there.
#ifndef SBC_CRASH_H
#define SBC_CRASH_H

#ifdef __cplusplus
extern "C" {
#endif

// Creates reports_dir if needed and installs the handlers for SIGSEGV, SIGBUS,
// SIGABRT, SIGILL, SIGFPE and SIGTRAP. Returns 0 on success, -1 on failure.
// A second call returns 0 and changes nothing.
int sbc_install(const char *reports_dir);

// Copies json (a JSON object, under 1 MiB) as the "metadata" of the next
// report; a longer one is replaced by {"truncated":true}. Never call it from a
// signal handler.
void sbc_set_metadata(const char *json);

// Takes a new snapshot of the loaded modules, so frames in libraries loaded
// after sbc_install are mapped too. Never call it from a signal handler.
void sbc_refresh_images(void);

#ifdef __cplusplus
}
#endif

#endif
