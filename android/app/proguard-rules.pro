# Keep media_kit & libmpv JNI/FFI bridge classes
-keep class com.alexmercerind.** { *; }
-dontwarn com.alexmercerind.**

# Keep Dart JNI interop classes
-keep class com.github.dart_lang.jni.** { *; }
-dontwarn com.github.dart_lang.jni.**

# Keep JNA & native bridge classes used by media_kit / plugins
-keep class com.sun.jna.** { *; }
-keep class * implements com.sun.jna.** { *; }
-dontwarn com.sun.jna.**
-keep class io.flutter.plugins.** { *; }

# Keep Android WebView @JavascriptInterface bridge methods for CatVod JS runtime
-keepattributes *Annotation*
-keep class com.cupo.cupo_x.**$JsBridge { *; }
-keepclassmembers class com.cupo.cupo_x.** {
    @android.webkit.JavascriptInterface <methods>;
}
