part of sound_stream;

/// 录音流（从原生端通过 EventChannel 收到 PCM16 小端单声道数据）
class RecorderStream {
  static final RecorderStream _instance = RecorderStream._internal();
  factory RecorderStream() => _instance;

  final _audioStreamController = StreamController<Uint8List>.broadcast();
  final _recorderStatusController = StreamController<SoundStreamStatus>.broadcast();

  RecorderStream._internal() {
    SoundStream();
    _eventsStreamController.stream.listen(_eventListener);
    _recorderStatusController.add(SoundStreamStatus.Unset);
    // 初始发出一帧空数据，方便 UI 初始化
    _audioStreamController.add(Uint8List(0));
  }

  /// 初始化录音（返回实际生效的采样率，可能与请求不同）
  Future<dynamic> initialize({int sampleRate = 16000, bool showLogs = false}) =>
      _methodChannel.invokeMethod<dynamic>("initializeRecorder", {
        "sampleRate": sampleRate,
        "showLogs": showLogs,
      });

  /// 开始/停止录音
  Future<dynamic> start() => _methodChannel.invokeMethod<dynamic>("startRecording");
  Future<dynamic> stop() => _methodChannel.invokeMethod<dynamic>("stopRecording");

  Stream<SoundStreamStatus> get status => _recorderStatusController.stream;
  Stream<Uint8List> get audioStream => _audioStreamController.stream;

  void _eventListener(dynamic event) {
    if (event == null) return;
    final String eventName = event["name"] ?? "";
    switch (eventName) {
      case "dataPeriod":
        // data 可能是 Uint8List / Int8List / List<int>
        final dynamic raw = event["data"];
        Uint8List? audioData;
        if (raw is Uint8List) {
          audioData = raw;
        } else if (raw is Int8List) {
          // 转换为无符号字节
          audioData = Uint8List.fromList(raw.map((e) => e & 0xFF).toList());
        } else if (raw is List) {
          audioData = Uint8List.fromList(List<int>.from(raw));
        }
        if (audioData != null && audioData.isNotEmpty) {
          _audioStreamController.add(audioData);
        }
        break;
      case "recorderStatus":
        final String status = event["data"] ?? "Unset";
        _recorderStatusController.add(SoundStreamStatus.values.firstWhere(
          (value) => _enumToString(value) == status,
          orElse: () => SoundStreamStatus.Unset,
        ));
        break;
      case "log":
        // 将原生日志打印到 Dart 控制台，便于排查问题
        // ignore: avoid_print
        print("[sound_stream][recorder] ${event["data"]}");
        break;
    }
  }

  void dispose() {
    stop();
    _recorderStatusController.close();
    _audioStreamController.close();
  }
}
