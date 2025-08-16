part of sound_stream;

/// 播放流（将 PCM16 小端单声道数据写入原生 AudioTrack）
class PlayerStream {
  static final PlayerStream _instance = PlayerStream._internal();
  factory PlayerStream() => _instance;

  final _playerStatusController = StreamController<SoundStreamStatus>.broadcast();
  final _audioStreamController = StreamController<Uint8List>();

  PlayerStream._internal() {
    SoundStream();
    _eventsStreamController.stream.listen(_eventListener);
    _playerStatusController.add(SoundStreamStatus.Unset);
    _audioStreamController.stream.listen((data) {
      writeChunk(data);
    });
  }

  /// 初始化播放器（返回实际生效的采样率）
  Future<dynamic> initialize({int sampleRate = 16000, bool showLogs = false, bool useMedia = false}) =>
      _methodChannel.invokeMethod("initializePlayer", {
        "sampleRate": sampleRate,
        "showLogs": showLogs,
        "useMedia": useMedia,
      });

  /// 开始/停止播放
  Future<dynamic> start() => _methodChannel.invokeMethod("startPlayer");
  Future<dynamic> stop() => _methodChannel.invokeMethod("stopPlayer");
  Future<dynamic> pause() => _methodChannel.invokeMethod("pausePlayer");
  Future<dynamic> resume() => _methodChannel.invokeMethod("resumePlayer");

  /// 重新同步播放：暂停 + 清空内部缓冲 + 继续播放
  Future<dynamic> reset() => _methodChannel.invokeMethod("resetPlayer");

  /// 写入一段 PCM 数据，返回当前原生写队列字节数（用于上层背压）
  Future<int> writeChunk(Uint8List data) async {
    final queued = await _methodChannel.invokeMethod("writeChunk", <String, dynamic>{"data": data});
    if (queued is int) return queued;
    return 0;
  }

  /// 开启/关闭原生直通（录音线程直接写播放器，Flutter 仍能收到数据用于可视化/录音）
  Future<dynamic> setNativeLoopback(bool enabled) =>
      _methodChannel.invokeMethod("setNativeLoopback", <String, dynamic>{"enabled": enabled});

  /// 设置音频事件(PCM)向上发射的间隔毫秒（0=不节流）。用于可视化节流，避免主线程过载。
  Future<dynamic> setEmitIntervalMs(int ms) =>
      _methodChannel.invokeMethod("setEmitIntervalMs", <String, dynamic>{"ms": ms});

  /// 限制每次上行PCM字节数（仅用于可视化）。
  Future<dynamic> setMaxEmitBytes(int bytes) =>
    _methodChannel.invokeMethod("setMaxEmitBytes", <String, dynamic>{"bytes": bytes});

  /// 标记是否正在录音到文件（录音时需要完整PCM）。
  Future<dynamic> setRecordingToFile(bool value) =>
    _methodChannel.invokeMethod("setRecordingToFile", <String, dynamic>{"value": value});

  /// 切换是否强制外放（true 外放；false 按系统媒体路由）
  Future<dynamic> usePhoneSpeaker(bool value) => _methodChannel
      .invokeMethod("usePhoneSpeaker", <String, dynamic>{"value": value});

  /// 设置播放端音效（目标增益：毫贝；低频增强强度：0..1000）
  Future<dynamic> setEffects({int targetGainMb = 0, int bassStrength = 0}) =>
      _methodChannel.invokeMethod("setEffects", <String, dynamic>{
        "targetGainMb": targetGainMb,
        "bassStrength": bassStrength,
      });

  Stream<SoundStreamStatus> get status => _playerStatusController.stream;
  StreamSink<Uint8List> get audioStream => _audioStreamController.sink;

  void _eventListener(dynamic event) {
    if (event == null) return;
    final String eventName = event["name"] ?? "";
    switch (eventName) {
      case "playerStatus":
        final String status = event["data"] ?? "Unset";
        _playerStatusController.add(SoundStreamStatus.values.firstWhere(
          (value) => _enumToString(value) == status,
          orElse: () => SoundStreamStatus.Unset,
        ));
        break;
      case "log":
  // 将原生日志打印到 Dart 控制台
        // ignore: avoid_print
        print("[sound_stream] ${event["data"]}");
        break;
    }
  }

  void dispose() {
    stop();
    _playerStatusController.close();
    _audioStreamController.close();
  }
}
