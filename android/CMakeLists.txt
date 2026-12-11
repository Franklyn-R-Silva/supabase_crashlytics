# libsupabase_crashlytics.so: the signal handler shared with iOS (../src) and its JNI glue.
cmake_minimum_required(VERSION 3.10)
project(supabase_crashlytics C)

add_library(supabase_crashlytics SHARED
  ../src/sbc_crash.c
  ../src/sbc_images_linux.c
  src/main/cpp/sbc_jni.c
)
target_include_directories(supabase_crashlytics PRIVATE ../src)
set_target_properties(supabase_crashlytics PROPERTIES C_STANDARD 11 C_STANDARD_REQUIRED ON)
target_compile_options(supabase_crashlytics PRIVATE -Wall -Wextra)
# 16 KB pages (Android 15 and later), whatever NDK the app builds with.
target_link_options(supabase_crashlytics PRIVATE "-Wl,-z,max-page-size=16384")
