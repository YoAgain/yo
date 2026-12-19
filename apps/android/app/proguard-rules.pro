# The Rust core through UniFFI and JNA: JNA finds the native functions, callbacks and structures by their Java names.
-keep class com.sun.jna.** { *; }
-keep class * extends com.sun.jna.** { *; }
-keep class * implements com.sun.jna.** { *; }
-keep class uniffi.** { *; }
-dontwarn java.awt.**

# Crash reports (CrashFrames) name renamed classes with their real lines: the build's mapping.txt (kept by CI per
# release build) puts them back. The source file's name is the same constant in every class.
-keepattributes SourceFile,LineNumberTable
-renamesourcefileattribute SourceFile
