// JNI glue between NativeCrash.kt and the signal handler of src/sbc_crash.c.
#include <jni.h>
#include <stdlib.h>

#include "sbc_crash.h"

JNIEXPORT jint JNICALL Java_dev_devfrs_supabase_1crashlytics_NativeCrash_nativeInstall(JNIEnv *env, jclass cls,
                                                                                      jstring reports_dir) {
  (void)cls;
  const char *dir = (*env)->GetStringUTFChars(env, reports_dir, NULL);
  if (dir == NULL) return -1;
  int rc = sbc_install(dir);
  (*env)->ReleaseStringUTFChars(env, reports_dir, dir);
  return rc;
}

JNIEXPORT void JNICALL Java_dev_devfrs_supabase_1crashlytics_NativeCrash_nativeSetMetadata(JNIEnv *env, jclass cls,
                                                                                          jbyteArray json) {
  (void)cls;
  jsize n = (*env)->GetArrayLength(env, json);
  char *copy = malloc((size_t)n + 1);
  if (copy != NULL) {
    (*env)->GetByteArrayRegion(env, json, 0, n, (jbyte *)copy);
    copy[n] = '\0';
    sbc_set_metadata(copy);
    free(copy);
  }
  // Libraries loaded since the last call (plugins, dlopen) get mapped too.
  sbc_refresh_images();
}

JNIEXPORT void JNICALL Java_dev_devfrs_supabase_1crashlytics_NativeCrash_nativeCrash(JNIEnv *env, jclass cls) {
  (void)env;
  (void)cls;
  // Volatile, so the compiler cannot see the null and turn the write into a trap.
  static int *volatile null_pointer;
  *null_pointer = 1;
}
