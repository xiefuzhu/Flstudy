# Flstudy Android Release R8 / ProGuard 规则

# 保留 Flutter 引擎与插件注册入口
-keep class io.flutter.app.** { *; }
-keep class io.flutter.plugin.** { *; }
-keep class io.flutter.util.** { *; }
-keep class io.flutter.view.** { *; }
-keep class io.flutter.** { *; }
-keep class io.flutter.plugins.** { *; }
-keep class dev.flstudy.MainActivity { *; }
-keepclassmembers class * {
    @android.webkit.JavascriptInterface <methods>;
}
-keep class dev.flstudy.MermaidBridge$JsCallback { *; }

# 保留 AndroidX / Kotlin 协程与注解必要信息
-dontwarn io.flutter.embedding.**
-dontwarn javax.annotation.**
-dontwarn org.codehaus.mojo.animal_sniffer.**
