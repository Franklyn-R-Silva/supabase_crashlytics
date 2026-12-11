package dev.devfrs.supabase_crashlytics

import android.os.Build

/** The `device` fields of contract section 2.1 that `initialize` returns. */
internal object DeviceInfo {
    fun current(): Map<String, Any?> = mapOf(
        "os_version" to osVersion(Build.VERSION.RELEASE, Build.VERSION.SDK_INT),
        "model" to Build.MODEL,
        "manufacturer" to Build.MANUFACTURER,
    )

    /** `15 (API 35)`: the release name alone does not tell previews and patch levels apart. */
    fun osVersion(release: String?, sdkInt: Int): String = "$release (API $sdkInt)"
}
