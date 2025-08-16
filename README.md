# 手机麦克风

基于 Flutter 的实时“手机麦克风”应用：点击开始录音，将手机麦克风采集到的媒体音以尽可能低延迟回放到系统输出（优先走媒体通道，连接蓝牙音箱时可作为无线麦克风使用）。

特性
- Material Design 3 界面
- 录音→实时回放（RecorderStream -> PlayerStream）
- 设置页可调：采样率（16k/44.1k/48k）、缓冲区大小（提示项 128/256/512/1024）、声道（插件当前为单声道）、输出到手机扬声器或系统路由（蓝牙）
- 参数持久化（SharedPreferences）

权限
- Android: RECORD_AUDIO（运行时申请）

构建
- Debug 运行：`flutter run`
- Release APK：`flutter build apk --release`

注意
- 当前使用的 sound_stream  插件仅支持 PCM 16-bit 单声道，采样率可配置。
- 超低延迟依赖于设备与系统音频栈，蓝牙链路通常会引入一定延迟（AAC/SBC 编码）。若想更低延迟，建议使用有线或支持低延迟编解码器（如 aptX LL/Adaptive）的设备。
