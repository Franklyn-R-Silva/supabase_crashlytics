/* SwiftPM and CocoaPods only compile sources inside the package root, so this
   forwards to the C shared with Android, as the Flutter FFI plugin template
   does. The header comes after the source to check its prototypes. */
#include "../../../../src/sbc_crash.c"
#include "include/supabase_crashlytics_native.h"
