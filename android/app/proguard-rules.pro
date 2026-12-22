# junrar logs through slf4j; without a binding slf4j falls back to a no-op
# logger at runtime, so the optional binder class may be absent.
-dontwarn org.slf4j.impl.StaticLoggerBinder
-dontwarn org.slf4j.impl.StaticMDCBinder
-dontwarn org.slf4j.impl.StaticMarkerBinder

# libarchive (RAR5): its native code creates and calls these classes by name
# (exceptions, callbacks, entry structs), which R8 cannot see.
-keep class me.zhanghai.android.libarchive.** { *; }
