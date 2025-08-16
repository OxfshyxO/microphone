# 保留 Flutter 与插件必要的反射入口点，避免压缩误删
-keep class io.flutter.** { *; }
-keep class io.flutter.plugins.** { *; }
-keep class vn.casperpas.sound_stream.** { *; }

# 保留 Google Play Core 相关类，避免 Flutter 延迟组件引用类被移除
-keep class com.google.android.play.core.** { *; }
-dontwarn com.google.android.play.core.**

# 保留 kotlin 元数据
-keep class kotlin.Metadata { *; }

# 对于 MethodChannel 反射访问的类名/方法名要保留
-keepclassmembers class * {
    @io.flutter.plugin.common.MethodChannel$MethodCallHandler *;
}

# 常见 AndroidX 保留（通常无需，但保险）
-dontwarn androidx.**
-dontwarn kotlin.**
-dontwarn org.jetbrains.annotations.**
