import 'dart:async';
import 'dart:math';
import 'dart:typed_data';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sound_stream/sound_stream.dart';
import 'package:dynamic_color/dynamic_color.dart';
import 'ui_kit.dart'; // 统一设计系统（Section 等基础组件）

final ValueNotifier<ThemeMode> appThemeMode = ValueNotifier(ThemeMode.system);

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Edge-to-edge for gesture navigation bars (HyperOS/Android 10+)
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
    systemNavigationBarColor: Colors.transparent,
    systemNavigationBarDividerColor: Colors.transparent,
    statusBarColor: Colors.transparent,
  ));
  // Load theme mode preference
  try {
    final prefs = await SharedPreferences.getInstance();
    final mode = prefs.getInt('themeMode') ?? 0; // 0 system,1 light,2 dark
    appThemeMode.value = switch (mode) { 1 => ThemeMode.light, 2 => ThemeMode.dark, _ => ThemeMode.system };
  } catch (_) {}
  runApp(const MicrophoneApp());
}

class MicrophoneApp extends StatelessWidget {
  const MicrophoneApp({super.key});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<ThemeMode>(
      valueListenable: appThemeMode,
      builder: (_, mode, __) {
        return DynamicColorBuilder(
          builder: (ColorScheme? lightDynamic, ColorScheme? darkDynamic) {
            final ColorScheme lightScheme = lightDynamic ??
                ColorScheme.fromSeed(seedColor: Colors.teal, brightness: Brightness.light);
            final ColorScheme darkScheme = darkDynamic ??
                ColorScheme.fromSeed(seedColor: Colors.teal, brightness: Brightness.dark);
            return MaterialApp(
              title: '手机麦克风',
              debugShowCheckedModeBanner: false,
              themeMode: mode,
              theme: ThemeData(
                useMaterial3: true,
                colorScheme: lightScheme,
              ),
              darkTheme: ThemeData(
                useMaterial3: true,
                colorScheme: darkScheme,
              ),
              home: const ShellPage(),
            );
          },
        );
      },
    );
  }
}

/// 应用外壳：提供底部导航，包含三个页面：
/// 1) 麦克风直通  2) 录音列表  3) 调试日志
class ShellPage extends StatefulWidget {
  const ShellPage({super.key});
  @override
  State<ShellPage> createState() => _ShellPageState();
}

class _ShellPageState extends State<ShellPage> {
  int _index = 0;
  final _homeKey = GlobalKey<_HomePageState>();

  @override
  Widget build(BuildContext context) {
    final pages = <Widget>[
      HomePage(key: _homeKey),
      const _RecordingsTab(),
      const LogsPage(),
    ];
    return Scaffold(
      body: IndexedStack(index: _index, children: pages),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _index,
        onDestinationSelected: (i) async {
          // 当进入“录音”页，先尝试停止直通，避免播放器与录音页面争用音频设备
          if (i == 1 && _index != 1) {
            await _homeKey.currentState?.stopLoopbackIfRunning();
          }
          setState(() => _index = i);
        },
        destinations: const [
          NavigationDestination(icon: Icon(Icons.hearing), label: '麦克风'),
          NavigationDestination(icon: Icon(Icons.library_music), label: '录音'),
          NavigationDestination(icon: Icon(Icons.bug_report), label: '日志'),
        ],
      ),
    );
  }
}

/// 录音页包装：负责异步获取文件夹并渲染现有 RecordingsPage
class _RecordingsTab extends StatelessWidget {
  const _RecordingsTab();
  Future<Directory> _getDir() async {
    final base = await getApplicationDocumentsDirectory();
    final dir = Directory('${base.path}/Recordings');
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<Directory>(
      future: _getDir(),
      builder: (context, snap) {
        if (!snap.hasData) {
          return const Scaffold(body: Center(child: CircularProgressIndicator()));
        }
        return RecordingsPage(recordingsDir: snap.data!);
      },
    );
  }
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final _recorder = RecorderStream();
  final _player = PlayerStream();

  StreamSubscription<Uint8List>? _micSub;
  // 仅录音模式：当未开始直通时，按需单独启动录音并订阅
  StreamSubscription<Uint8List>? _fileRecSub;
  bool _running = false;
  bool _initializing = true;

  // Settings
  late SharedPreferences _prefs;
  int _sampleRate = 48000; // 16k/44.1k/48k supported; plugin defaults to 16k
  int _bufferSize = 256; // frames (hint only)
  int _channels = 1; // sound_stream currently supports mono only
  bool _usePhoneSpeaker = false; // false -> 遵循系统路由(如蓝牙音箱)
  bool _enableLogs = false; // 是否启用调试日志（关闭可降低卡顿与发热）
  int _targetGainMb = 600; // 默认 +6dB 提升播放响度
  int _bassStrength = 0;   // 低频增强强度（0..1000）
  int _reverbMix = 0;      // 混响强度（0..1000 => 0..100%）；尾音随强度自动调整
  int _recordQuality = 0;  // 录音质量：0高(原始采样率)、1中(约半码率)、2低(更小文件)
  // 输入侧音效（录制渲染）状态：一阶低通用于低频增强
  double _lpY = 0.0; // 低通滤波器状态
  double _lpA = 0.0; // 低通系数
  int _lpSr = 0;     // 上次用于计算系数的采样率
  // 混响状态（轻量 Freeverb 风格：并联 comb + 串联 all-pass）
  int _rvSr = 0;                // 上次初始化使用的采样率
  int _rvTimeMsCached = 0;      // 上次使用的尾音时长
  // 并联 comb 滤波器
  List<List<double>>? _rvCombBufs;
  List<int>? _rvCombIdx;
  List<int>? _rvCombLens;
  double _rvCombFeedback = 0.0; // 反馈系数（由尾音时长估算）
  // comb 阻尼（反馈端低通），避免金属颤动
  List<double>? _rvCombDamp;
  List<double>? _rvCombFilt; // 每个 comb 的一阶低通状态
  // 串联 all-pass 扩散器
  List<List<double>>? _rvApBufs;
  List<int>? _rvApIdx;
  List<int>? _rvApLens;
  static const double _rvApFeedback = 0.5; // all-pass 系数（固定）
  // 预延迟（predelay）
  List<double>? _rvPre;
  int _rvPreIdx = 0;
  int _rvPreLen = 0;

  // 电平（0..1），用于线性电平条
  double _level = 0.0; // 0..1
  Timer? _levelDecay;
  // 额外：低通滤波后的电平，用于 UI，减小闪烁
  double _levelSmooth = 0.0;

  // Visualization bars
  static const int _barCount = 20;
  List<double> _bars = List<double>.filled(_barCount, 0);


  // 录音到文件（WAV）
  bool _recordingToFile = false;
  BytesBuilder? _recordBuf;
  bool _recordingOnly = false; // 未开始直通时的仅录音标记
  bool _nativeLoopback = false; // 是否启用原生直通（启用时 Dart 不写入播放器）
  // 录音时长统计
  int _recordedBytes = 0; // 已录制PCM字节数（16-bit mono）
  int? _recordingSampleRate; // 录音发生时的采样率
  Duration _recordingElapsed = Duration.zero; // 显示的录音时长
  Timer? _recElapsedTicker; // 定时刷新器
  // 降码率录音抽取状态
  // 简化抽取器状态（平均抽取）：factor=1/2/4
  int _recDecimFactor = 1;
  double _recSum = 0.0;
  int _recCount = 0;

  // 数据接收统计与看门狗：用于诊断“没有波形/没声音”
  int _bytesSinceStart = 0;
  DateTime? _lastDataAt;
  Timer? _dataWatchdog;
  // 首页“录音”卡片展开控制
  bool _recordSectionExpanded = true;

  @override
  void initState() {
    super.initState();
    _loadSettings().then((_) => _initAudio());
  }

  @override
  void dispose() {
    _micSub?.cancel();
    _levelDecay?.cancel();
    _dataWatchdog?.cancel();
  _stopRecElapsedTicker();
    super.dispose();
  }

  Future<void> _loadSettings() async {
    _prefs = await SharedPreferences.getInstance();
    setState(() {
      _sampleRate = _prefs.getInt('sampleRate') ?? 48000;
      _bufferSize = _prefs.getInt('bufferSize') ?? 256;
      _channels = _prefs.getInt('channels') ?? 1;
      _usePhoneSpeaker = _prefs.getBool('usePhoneSpeaker') ?? false;
  _enableLogs = _prefs.getBool('enableLogs') ?? false;
  _targetGainMb = _prefs.getInt('targetGainMb') ?? 600;
  _bassStrength = _prefs.getInt('bassStrength') ?? 0;
  _reverbMix = _prefs.getInt('reverbMix') ?? 0;
  _recordQuality = _prefs.getInt('recordQuality') ?? 0;
    });
  }

  // —— 录音时长显示 ——
  void _startRecElapsedTicker() {
    _recElapsedTicker?.cancel();
    // 约 10Hz 刷新，UI 足够流畅
    _recElapsedTicker = Timer.periodic(const Duration(milliseconds: 100), (_) {
      if (!mounted || !_recordingToFile) return;
      final sr = _recordingSampleRate ?? _sampleRate;
      if (sr <= 0) return;
      // PCM16 mono: 每帧2字节
      final frames = _recordedBytes ~/ 2;
      final ms = (frames * 1000) ~/ sr;
      setState(() {
        _recordingElapsed = Duration(milliseconds: ms);
      });
    });
  }

  void _stopRecElapsedTicker() {
    _recElapsedTicker?.cancel();
    _recElapsedTicker = null;
  }

  Future<void> _saveSettings() async {
    await _prefs.setInt('sampleRate', _sampleRate);
    await _prefs.setInt('bufferSize', _bufferSize);
    await _prefs.setInt('channels', _channels);
    await _prefs.setBool('usePhoneSpeaker', _usePhoneSpeaker);
  await _prefs.setBool('enableLogs', _enableLogs);
  await _prefs.setInt('targetGainMb', _targetGainMb);
  await _prefs.setInt('bassStrength', _bassStrength);
  await _prefs.setInt('reverbMix', _reverbMix);
  await _prefs.setInt('recordQuality', _recordQuality);
  }

  Future<void> _initAudio() async {
    setState(() => _initializing = true);

    // Request mic permission
    final status = await Permission.microphone.request();
    if (!status.isGranted) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('需要麦克风权限才能录音')),
        );
      }
      setState(() => _initializing = false);
      return;
    }

    // Initialize recorder & player with current sample rate
    try {
  final recRate = await _recorder.initialize(sampleRate: _sampleRate, showLogs: _enableLogs) as int?;
      if (recRate != null && recRate > 0) _sampleRate = recRate;
  final plyRate = await _player.initialize(sampleRate: _sampleRate, showLogs: _enableLogs) as int?;
      if (plyRate != null && plyRate > 0) _sampleRate = plyRate;
  await _player.usePhoneSpeaker(_usePhoneSpeaker);
  // 若启用“录制渲染音效”，则禁用播放器侧音效，避免重复叠加
  final useInputFx = _isInputFxActive();
  await _player.setEffects(
    targetGainMb: useInputFx ? 0 : _targetGainMb,
    bassStrength: useInputFx ? 0 : _bassStrength,
  );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('音频初始化失败: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _initializing = false);
    }
  }

  Future<void> _start() async {
    if (_running) return;
    // Ensure permission still granted
    if (!await Permission.microphone.isGranted) {
      final s = await Permission.microphone.request();
      if (!s.isGranted) return;
    }

    try {
      // Re-initialize in case settings changed
  final recRate = await _recorder.initialize(sampleRate: _sampleRate, showLogs: _enableLogs) as int?;
      if (recRate != null && recRate > 0) _sampleRate = recRate;
  final plyRate = await _player.initialize(sampleRate: _sampleRate, showLogs: _enableLogs) as int?;
      if (plyRate != null && plyRate > 0) _sampleRate = plyRate;
  await _player.usePhoneSpeaker(_usePhoneSpeaker);
  final useInputFx = _isInputFxActive();
  await _player.setEffects(
    targetGainMb: useInputFx ? 0 : _targetGainMb,
    bassStrength: useInputFx ? 0 : _bassStrength,
  );

  // 降低主线程负载：将可视化数据发射频率限制到 ~30fps，并限制每次上行字节数
  await _player.setEmitIntervalMs(33);
  await _player.setMaxEmitBytes(1024);
  await _player.start();
  // 启用录制渲染音效时，关闭原生直通，改由 Dart 处理后写入播放器
  _nativeLoopback = !useInputFx;
  await _player.setNativeLoopback(_nativeLoopback);
      await _recorder.start();

      _micSub?.cancel();
      _micSub = _recorder.audioStream.listen((data) {
        // 收到一帧 PCM：更新电平/柱状图，并写入播放端
        final processed = _applyInputFxIfNeeded(data);
        _updateLevel(processed);
        _updateBars(processed);
        // 原生直通时不由 Dart 写入，避免双重写入造成缓冲溢出
        if (!_nativeLoopback) {
          _player.writeChunk(processed);
        }
        // 统计接收字节，用于诊断
        _bytesSinceStart += processed.length;
        _lastDataAt = DateTime.now();
        // 若正在录音，按所选录音质量降采样并追加缓冲（内部会累计已录字节供时长显示）
        if (_recordingToFile) {
          _appendRecordingPcm(processed);
        }
      });

      // 启动数据看门狗：1.5 秒无数据则提示
      _startDataWatchdog();
      _startLevelDecay();
      if (mounted) setState(() => _running = true);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('启动失败: $e')),
        );
      }
    }
  }

  // 启动数据看门狗：周期检查是否有数据进来
  void _startDataWatchdog() {
    _dataWatchdog?.cancel();
    _bytesSinceStart = 0;
    _lastDataAt = null;
    _dataWatchdog = Timer.periodic(const Duration(milliseconds: 500), (_) {
      if (!mounted || !_running) return;
      final last = _lastDataAt;
      final noDataFor = last == null
          ? const Duration(days: 1)
          : DateTime.now().difference(last);
      if (_bytesSinceStart == 0 && noDataFor > const Duration(seconds: 1)) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('未收到麦克风数据，请检查权限或是否有其它应用占用麦克风')),
        );
        // 只提示一次
        _bytesSinceStart = -1;
      }
    });
  }

  void _startLevelDecay() {
    _levelDecay?.cancel();
  _levelDecay = Timer.periodic(const Duration(milliseconds: 33), (_) {
      if (!mounted) return;
      setState(() {
    _level = max(0.0, _level - 0.08);
      });
    });
  }

  void _updateLevel(Uint8List data) {
    if (data.isEmpty) return;
    // PCM16 mono, compute RMS normalized
    int sumSq = 0;
    for (int i = 0; i < data.length; i += 2) {
      if (i + 1 >= data.length) break;
      final int lo = data[i];
      final int hi = data[i + 1];
      int sample = (hi << 8) | (lo & 0xff);
      if (sample & 0x8000 != 0) sample = sample - 0x10000; // sign extend
      sumSq += sample * sample;
    }
    final n = (data.length / 2).floor().clamp(1, 1 << 30);
    var rms = sqrt(sumSq / n) / 32768.0;
    // 提升可视化灵敏度（仅显示）：先做增益再用开方拉升中小幅度
    var vis = (rms * 3.0).clamp(0.0, 1.0); // 视觉增益
    vis = sqrt(vis); // gamma≈0.5
    final next = vis.clamp(0.0, 1.0);
    // 低通滤波：alpha 越小越平滑；这里取 0.25
    const alpha = 0.25;
    setState(() {
      _level = next;
      _levelSmooth = _levelSmooth * (1.0 - alpha) + next * alpha;
    });
  }

  void _updateBars(Uint8List data) {
    if (data.isEmpty) return;
    // Split into windows and compute peak per window
    final win = max(1, (data.length / (_barCount * 2)).floor());
    final List<double> peaks = List<double>.filled(_barCount, 0);
    int idx = 0;
  for (int b = 0; b < _barCount; b++) {
      double peak = 0;
      for (int i = 0; i < win; i++) {
        final bi = idx * 2;
        if (bi + 1 >= data.length) break;
        final lo = data[bi];
        final hi = data[bi + 1];
  int s = (hi << 8) | (lo & 0xff);
  if ((s & 0x8000) != 0) s -= 0x10000;
  var v = (s.abs() / 32768.0).clamp(0.0, 1.0);
  v = (v * 3.0).clamp(0.0, 1.0); // 视觉增益
  v = sqrt(v); // 提升可见度
        if (v > peak) peak = v;
        idx++;
        if (idx * 2 >= data.length) break;
      }
      peaks[b] = peak;
      if (idx * 2 >= data.length) break;
    }
    setState(() {
      for (int i = 0; i < _barCount; i++) {
        // Slightly faster animation to make movement more visible
        _bars[i] = max(peaks[i], _bars[i] - 0.06);
      }
    });
  }

  Future<void> _stop() async {
    if (!_running) return;
    try {
  await _recorder.stop();
  _nativeLoopback = false;
  await _player.setNativeLoopback(false);
      await _player.stop();
      await _micSub?.cancel();
      _micSub = null;
    } finally {
      _levelDecay?.cancel();
  _dataWatchdog?.cancel();
      if (mounted) setState(() => _running = false);
    }
  }

  /// 外部切换到“录音”页时调用，若正在直通则优雅停止
  Future<void> stopLoopbackIfRunning() async {
    if (_running) {
      await _stop();
    }
  }

  Future<void> _openSettings() async {
    final changed = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => SettingsPage(
          sampleRate: _sampleRate,
          bufferSize: _bufferSize,
          channels: _channels,
          usePhoneSpeaker: _usePhoneSpeaker,
          enableLogs: _enableLogs,
          targetGainMb: _targetGainMb,
          bassStrength: _bassStrength,
          reverbMix: _reverbMix,
        ),
      ),
    );

    if (changed == true) {
      await _loadSettings();
      await _saveSettings();
      // Re-init if not running, or restart if running
      if (_running) {
        await _stop();
        await _start();
      } else {
        await _initAudio();
      }
    }
  }

  /// 切换“录音到文件”（第二次点击会停止并保存为 WAV）
  Future<void> _toggleRecordToFile() async {
    if (!_recordingToFile) {
    _recordBuf = BytesBuilder(copy: false);
      setState(() => _recordingToFile = true);
  try { await _player.setRecordingToFile(true); } catch (_) {}
  // 初始化录音计时
  _recordedBytes = 0;
  // 先按当前采样率准备一次（若仅录音模式下原生返回不同采样率，稍后会再更新）
  _prepareRecordingPipeline();
  _recordingElapsed = Duration.zero;
  _startRecElapsedTicker();
      if (!_running) {
        // 未开始直通：进入仅录音模式（不启动播放器），保证能录到数据
        // 权限检查
        if (!await Permission.microphone.isGranted) {
          final s = await Permission.microphone.request();
          if (!s.isGranted) {
            setState(() => _recordingToFile = false);
            return;
          }
        }
        try {
          // 初始化并启动录音（遵循当前采样率与日志开关）
          final recRate = await _recorder.initialize(sampleRate: _sampleRate, showLogs: _enableLogs) as int?;
          if (recRate != null && recRate > 0) _sampleRate = recRate;
          // 以最终生效的采样率重新配置录音降采样管线
          _prepareRecordingPipeline();
          await _recorder.start();
          _fileRecSub?.cancel();
          _fileRecSub = _recorder.audioStream.listen((data) {
            if (data.isEmpty) return;
            final processed = _applyInputFxIfNeeded(data);
            _appendRecordingPcm(processed);
            // 顺便更新可视化，给用户录音反馈
            _updateLevel(processed);
            _updateBars(processed);
          });
          _recordingOnly = true;
        } catch (e) {
          setState(() => _recordingToFile = false);
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('启动录音失败: $e')));
          }
          return;
        }
      }
  // 不使用底部 SnackBar，避免遮挡控件
      return;
    }
    // Stop and save WAV
    try {
      // 若存在未满一个抽取窗口的残留，补写一个平均样本，避免末尾被截断
      if (_recCount > 0 && _recordBuf != null) {
        final v = (_recSum / max(1, _recCount)).round().clamp(-32768, 32767);
        _recordBuf!.add([v & 0xff, (v >> 8) & 0xff]);
        _recordedBytes += 2;
        _recSum = 0.0; _recCount = 0;
      }
      final pcm = _recordBuf?.toBytes() ?? Uint8List(0);
      if (pcm.isEmpty) {
  // 保持安静失败提示，避免遮挡操作
        return;
      }
      final dir = await _getRecordingsDir();
      final ts = DateTime.now();
  final srSave = _recordingSampleRate ?? _sampleRate;
  final name = 'REC_${ts.year}${ts.month.toString().padLeft(2, '0')}${ts.day.toString().padLeft(2, '0')}_${ts.hour.toString().padLeft(2, '0')}${ts.minute.toString().padLeft(2, '0')}${ts.second.toString().padLeft(2, '0')}_${srSave}Hz.wav';
      final file = File('${dir.path}/$name');
  final wav = _buildWav(pcm, sampleRate: srSave, channels: 1, bitsPerSample: 16);
      await file.writeAsBytes(wav, flush: true);
  // 可考虑在录音卡片中增加最近文件提示（此处不弹出）
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('保存失败: $e')));
      }
    } finally {
      // 若是仅录音模式，需要停止原生录音并清理订阅
      if (_recordingOnly) {
        try { await _fileRecSub?.cancel(); } catch (_) {}
        _fileRecSub = null;
        try { await _recorder.stop(); } catch (_) {}
        _recordingOnly = false;
      }
      _recordBuf = null;
  setState(() => _recordingToFile = false);
  try { await _player.setRecordingToFile(false); } catch (_) {}
  _stopRecElapsedTicker();
  // 重置抽取状态
  _recDecimFactor = 1; _recSum = 0.0; _recCount = 0; _recordingSampleRate = null;
    }
  }

  /// 取消保存：停止录音但不写文件，清空缓冲。
  Future<void> _cancelRecordToFile() async {
    if (!_recordingToFile) return;
    try {
      // 若是仅录音模式，需要停止原生录音并清理订阅
      if (_recordingOnly) {
        try { await _fileRecSub?.cancel(); } catch (_) {}
        _fileRecSub = null;
        try { await _recorder.stop(); } catch (_) {}
        _recordingOnly = false;
      }
      // 清空缓冲并复位显示
      _recordBuf = null;
      _recordedBytes = 0;
  _recordingSampleRate = null;
    } finally {
      setState(() => _recordingToFile = false);
      try { await _player.setRecordingToFile(false); } catch (_) {}
      _stopRecElapsedTicker();
  // 重置抽取状态
  _recDecimFactor = 1; _recSum = 0.0; _recCount = 0;
    }
  }

  // _openRecordings 已移除：底部已有“录音”页入口

  Future<Directory> _getRecordingsDir() async {
    final base = await getApplicationDocumentsDirectory();
    final dir = Directory('${base.path}/Recordings');
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: const Text('手机麦克风'),
        actions: [
          // 赞助入口已移除（仍可在设置页查看“赞助与支持”）
          IconButton(
            icon: const Icon(Icons.help_outline),
            tooltip: '使用说明',
            onPressed: () => _showHelp(context),
          ),
          IconButton(
            icon: const Icon(Icons.settings),
            tooltip: '设置',
            onPressed: _openSettings,
          ),
        ],
      ),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // 1) 录音状态（电平 + 可视化 + 简要信息）
              Card(
                clipBehavior: Clip.antiAlias,
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(_running ? Icons.graphic_eq : Icons.show_chart,
                              color: _running ? cs.primary : cs.onSurfaceVariant),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text('录音状态',
                                style: Theme.of(context).textTheme.titleMedium),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
          SizedBox(
                        height: 10,
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(5),
                          child: LinearProgressIndicator(
            value: _levelSmooth,
                            backgroundColor: cs.surfaceContainerHighest,
            // 使用稳定颜色避免频繁重绘导致的“闪”
            color: cs.primary,
                          ),
                        ),
                      ),
                      const SizedBox(height: 14),
                      SizedBox(
                        height: 48,
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.end,
                          children: List.generate(_barCount, (i) {
                            final h = (4 + _bars[i] * 44).clamp(4, 48).toDouble();
                            return Expanded(
                              child: Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 1.5),
                                child: AnimatedContainer(
                                  duration: const Duration(milliseconds: 80),
                                  curve: Curves.easeOut,
                                  height: h,
                                  decoration: BoxDecoration(
                                    color: _bars[i] > 0.8 ? Colors.red : (_bars[i] > 0.4 ? cs.primary : cs.secondary),
                                    borderRadius: BorderRadius.circular(3),
                                  ),
                                ),
                              ),
                            );
                          }),
                        ),
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 12,
                        runSpacing: 8,
                        children: [
                          _InfoChip(label: '采样率', value: '${_sampleRate}Hz'),
                          _InfoChip(label: '缓冲', value: '${_bufferSize}帧'),
                          _InfoChip(label: '声道', value: _channels == 1 ? '单声道' : '双声道'),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 12),
              // 2) 麦克风（开始/停止 + 路由）
              Card(
                clipBehavior: Clip.antiAlias,
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(_running ? Icons.hearing : Icons.hearing_disabled,
                              color: _running ? cs.primary : cs.onSurfaceVariant),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text('麦克风', style: Theme.of(context).textTheme.titleMedium),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      Row(children: [
                        Expanded(
                          child: FilledButton.icon(
                            onPressed: _initializing
                                ? null
                                : () {
                                    if (_running) {
                                      _stop();
                                    } else {
                                      _start();
                                    }
                                  },
                            icon: Icon(_running ? Icons.stop_circle : Icons.play_circle),
                            label: Text(_running ? '停止' : '开始'),
                          ),
                        ),
                        const SizedBox(width: 12),
                        SegmentedButton<bool>(
                          segments: const [
                            ButtonSegment<bool>(value: false, label: Text('系统'), icon: Icon(Icons.devices)),
                            ButtonSegment<bool>(value: true, label: Text('外放'), icon: Icon(Icons.volume_up)),
                          ],
                          selected: {_usePhoneSpeaker},
                          onSelectionChanged: _initializing
                              ? null
                              : (s) async {
                                  final v = s.first;
                                  setState(() => _usePhoneSpeaker = v);
                                  await _player.usePhoneSpeaker(_usePhoneSpeaker);
                                },
                        ),
                      ]),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 12),
              // 3) 录音 —— 使用统一 Section 组件，支持点击标题折叠/展开动画
              Section(
                icon: _recordingToFile ? Icons.mic : Icons.mic_none,
                title: _recordingToFile ? '正在录音…' : '录音',
                // 右侧动作：开始/停止按钮（保持原逻辑）
                trailing: _recordingToFile
                    ? Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: [
                          // 上：保存
                          FilledButton.tonal(
                            onPressed: _toggleRecordToFile,
                            child: Row(children: const [
                              Icon(Icons.stop),
                              SizedBox(width: 6),
                              Text('停止并保存'),
                            ]),
                          ),
                          const SizedBox(height: 8),
                          // 下：取消保存
                          OutlinedButton.icon(
                            onPressed: _cancelRecordToFile,
                            icon: const Icon(Icons.cancel),
                            label: const Text('取消保存'),
                          ),
                        ],
                      )
                    : FilledButton.tonal(
                        onPressed: _initializing ? null : _toggleRecordToFile,
                        child: Row(children: const [
                          Icon(Icons.fiber_manual_record, color: Colors.red),
                          SizedBox(width: 6),
                          Text('开始'),
                        ]),
                      ),
                onTap: () => setState(() => _recordSectionExpanded = !_recordSectionExpanded),
                expanded: _recordSectionExpanded,
                // 内容区：时长提示 + 操作说明
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (_recordingToFile) ...[
                      // 录音进行中显示累计时长
                      Text('时长 $recordingElapsedStr', style: TextStyle(color: Theme.of(context).colorScheme.primary)),
                      const SizedBox(height: 8),
                    ],
                    const Text('提示：文件以 WAV 保存到本地“Recordings”文件夹，可在底部“录音”页查看与播放。', style: TextStyle(fontSize: 12)),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // _openSponsor 已移除：赞助入口在设置页中保留

  void _showHelp(BuildContext context) {
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (_) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: const [
                Text('这是什么应用？', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
                SizedBox(height: 8),
                Text('“手机麦克风”可以将手机的麦克风采集到的声音以极低延迟回放到手机输出设备（外放/系统媒体路由）。'),
                SizedBox(height: 12),
                Text('如何使用？', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
                SizedBox(height: 6),
                Text('1. 在首页点击“开始”，看到电平/柱状波动说明已采集到声音。'),
                Text('2. 通过右侧“系统/外放”切换输出路由；默认遵循系统媒体路由。'),
                Text('3. 可在顶部“音量与音效”调整增益和低频增强。'),
                Text('4. 需要保存录音时，使用“录音到文件”，在录音列表中回放并支持拖动进度。'),
                SizedBox(height: 12),
                Text('提示：如遇杂音，可在设置中切换采样率为 44.1kHz；启用外放时注意避免啸叫。', style: TextStyle(fontSize: 12)),
                SizedBox(height: 8),
              ],
            ),
          ),
        );
      },
    );
  }

  // 录音时长的 mm:ss 展示
  String get recordingElapsedStr {
    final total = _recordingElapsed.inSeconds;
    final m = (total ~/ 60).toString().padLeft(2, '0');
    final s = (total % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  // —— 录制渲染音效 ——
  bool _isInputFxActive() => (_targetGainMb != 0) || (_bassStrength > 0) || (_reverbMix > 0);

  // 初始化/更新混响的延迟线参数（按采样率缩放），仅在启用混响时调用
  void _ensureReverbState() {
    final sr = _sampleRate;
  // 将混响强度映射为尾音长度：0%→200ms，100%→1800ms
  final mix = (_reverbMix.clamp(0, 1000) / 1000.0);
  final timeMs = (200 + mix * 1600).round();
    if (_rvSr == sr && _rvTimeMsCached == timeMs && _rvCombBufs != null && _rvApBufs != null) return;
    _rvSr = sr;
    _rvTimeMsCached = timeMs;
  // 参考 Freeverb 的 44.1kHz 延迟，按当前采样率缩放，选择互素长度减少梳状干涉
  double scale = sr / 44100.0;
  // 使用更多互素 comb 延迟，扩散更均匀；all-pass 取中短延迟
  List<int> combBase = [1116, 1188, 1277, 1356, 1422, 1491];
  List<int> apBase = [225, 556, 441];
    _rvCombLens = combBase.map((b) => max(1, (b * scale).round())).toList();
    _rvApLens = apBase.map((b) => max(1, (b * scale).round())).toList();
    // 反馈系数：保证在 timeMs 内约 -60dB 衰减（1e-3），按每个 comb 的延迟周期折算
    // 取最短 comb 延迟作为基准，稍作保守
    final minDelay = _rvCombLens!.reduce(min);
    final timeSec = timeMs / 1000.0;
    _rvCombFeedback = timeSec <= 0 ? 0.0 : pow(0.001, minDelay / (sr * timeSec)) as double;
  // 分配缓冲
  _rvCombBufs = List.generate(_rvCombLens!.length, (i) => List<double>.filled(_rvCombLens![i], 0.0, growable: false));
  _rvCombIdx = List<int>.filled(_rvCombLens!.length, 0);
  _rvCombDamp = List<double>.filled(_rvCombLens!.length, 0.3); // 温和阻尼
  _rvCombFilt = List<double>.filled(_rvCombLens!.length, 0.0);
  _rvApBufs = List.generate(_rvApLens!.length, (i) => List<double>.filled(_rvApLens![i], 0.0, growable: false));
  _rvApIdx = List<int>.filled(_rvApLens!.length, 0);
  // 预延迟约 20ms，增强直达声分离（避免颤动感）
  _rvPreLen = max(1, (sr * 0.02).round());
  _rvPre = List<double>.filled(_rvPreLen, 0.0);
  _rvPreIdx = 0;
  }

  void _ensureLpCoeff() {
    if (_lpSr == _sampleRate && _lpA > 0) return;
    _lpSr = _sampleRate;
    // 目标低通截止频率 ~200Hz（用于低频增强提取）
    const fc = 200.0;
    final x = -2.0 * 3.141592653589793 * fc / _lpSr;
  _lpA = 1.0 - exp(x);
    if (_lpA.isNaN || _lpA.isInfinite || _lpA <= 0) {
      _lpA = 0.1;
    }
  }

  Uint8List _applyInputFxIfNeeded(Uint8List data) {
    if (!_isInputFxActive()) return data;
    _ensureLpCoeff();
    final dB = _targetGainMb / 100.0;
    final gain = pow(10.0, dB / 20.0) as double;
    final bassMix = (_bassStrength.clamp(0, 1000) / 1000.0) * 0.8;
    final rvMix = (_reverbMix.clamp(0, 1000) / 1000.0);
    final hasReverb = rvMix > 0.0;
    if (hasReverb) {
      _ensureReverbState();
    }
    final out = Uint8List(data.length);
    for (int i = 0; i + 1 < data.length; i += 2) {
      final lo = data[i];
      final hi = data[i + 1];
      int s = (hi << 8) | (lo & 0xff);
      if ((s & 0x8000) != 0) s -= 0x10000;
      final x = s.toDouble();
      _lpY = _lpY + _lpA * (x - _lpY);
      double vDry = x + bassMix * _lpY;
      double v = vDry;
      if (hasReverb && _rvCombBufs != null && _rvApBufs != null) {
        // 预延迟
        double xPre = vDry;
        if (_rvPre != null && _rvPreLen > 0) {
          xPre = _rvPre![_rvPreIdx];
          _rvPre![_rvPreIdx] = vDry;
          _rvPreIdx++;
          if (_rvPreIdx >= _rvPreLen) _rvPreIdx = 0;
        }
        // 并联 comb（带阻尼）
        double y = 0.0;
        final cb = _rvCombBufs!;
        final ci = _rvCombIdx!;
        final cl = _rvCombLens!;
        final g = _rvCombFeedback;
        final cd = _rvCombDamp!;
        final cf = _rvCombFilt!;
        for (int k = 0; k < cb.length; k++) {
          final buf = cb[k];
          int idx = ci[k];
          final outk = buf[idx];
          // 反馈端低通（阻尼），减少颤动
          final fk = cf[k] + (1.0 - cd[k]) * (outk - cf[k]);
          cf[k] = fk;
          // 反馈写入
          buf[idx] = xPre + fk * g;
          idx++;
          if (idx >= cl[k]) idx = 0;
          ci[k] = idx;
          y += outk;
        }
        y /= cb.length;
        // 串联 all-pass
        final ab = _rvApBufs!;
        final ai = _rvApIdx!;
        final al = _rvApLens!;
        for (int sIdx = 0; sIdx < ab.length; sIdx++) {
          final buf = ab[sIdx];
          int idx = ai[sIdx];
          final bufOut = buf[idx];
          final z = y + (-_rvApFeedback) * bufOut;
          buf[idx] = z;
          idx++;
          if (idx >= al[sIdx]) idx = 0;
          ai[sIdx] = idx;
          y = bufOut + z * _rvApFeedback;
        }
        // 干湿混合
        v = vDry * (1.0 - rvMix) + y * rvMix;
      }
      v *= gain;
      if (v > 32767.0) v = 32767.0;
      if (v < -32768.0) v = -32768.0;
      final si = v.toInt();
      out[i] = si & 0xff;
      out[i + 1] = (si >> 8) & 0xff;
    }
    return out;
  }

  // —— 录音降码率管线 ——
  void _prepareRecordingPipeline() {
    // 根据选项确定抽取倍数与保存的采样率
    final factor = (_recordQuality <= 0)
        ? 1
        : (_recordQuality == 1 ? 2 : 4);
    _recDecimFactor = factor;
    _recSum = 0.0;
    _recCount = 0;
    final srOut = max(4000, _sampleRate ~/ factor);
    _recordingSampleRate = srOut;
  }

  void _appendRecordingPcm(Uint8List data) {
    if (!_recordingToFile) return;
    final buf = _recordBuf;
    if (buf == null || data.isEmpty) return;
    final factor = _recDecimFactor <= 1 ? 1 : (_recDecimFactor == 2 ? 2 : 4);
    if (factor == 1) {
      buf.add(data);
      _recordedBytes += data.length;
      return;
    }
    // 平均抽取（简单低通）：每 factor 个样本求平均作为一个输出样本
    final out = BytesBuilder(copy: false);
    for (int i = 0; i + 1 < data.length; i += 2) {
      final lo = data[i];
      final hi = data[i + 1];
      int s = (hi << 8) | (lo & 0xff);
      if ((s & 0x8000) != 0) s -= 0x10000;
      _recSum += s.toDouble();
      _recCount++;
      if (_recCount >= factor) {
        var v = (_recSum / factor).round().clamp(-32768, 32767);
        out.add([v & 0xff, (v >> 8) & 0xff]);
        _recSum = 0.0;
        _recCount = 0;
      }
    }
    final bytes = out.toBytes();
    if (bytes.isNotEmpty) {
      buf.add(bytes);
      _recordedBytes += bytes.length;
    }
  }
}

class _InfoChip extends StatelessWidget {
  const _InfoChip({required this.label, required this.value});
  final String label;
  final String value;
  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Chip(
      side: BorderSide(color: cs.outlineVariant),
      label: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text('$label: ', style: const TextStyle(fontWeight: FontWeight.w500)),
          Text(value),
        ],
      ),
    );
  }

}
// <<< end of _InfoChip

class SettingsPage extends StatefulWidget {
  const SettingsPage({
    super.key,
    required this.sampleRate,
    required this.bufferSize,
    required this.channels,
    required this.usePhoneSpeaker,
  required this.enableLogs,
  required this.targetGainMb,
  required this.bassStrength,
  required this.reverbMix,
  this.initialExpandSponsor = false,
  });

  final int sampleRate;
  final int bufferSize;
  final int channels;
  final bool usePhoneSpeaker;
  final bool enableLogs;
  final int targetGainMb;
  final int bassStrength;
  final int reverbMix;
  final bool initialExpandSponsor;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  late int _sampleRate;
  late int _bufferSize;
  late int _channels;
  late bool _usePhoneSpeaker;
  late bool _enableLogs;
  late int _targetGainMb;
  late int _bassStrength;
  late int _reverbMix;
  late int _recordQuality;

  final _sampleRates = const [16000, 44100, 48000];
  final _bufferSizes = const [128, 256, 512, 1024];
  final _channelCounts = const [1, 2];
  PackageInfo? _pkg;
  final _scrollController = ScrollController();
  final _sponsorKey = GlobalKey();
  bool _sponsorExpanded = false; // 默认折叠

  @override
  void initState() {
    super.initState();
    _sampleRate = widget.sampleRate;
    _bufferSize = widget.bufferSize;
    _channels = widget.channels;
    _usePhoneSpeaker = widget.usePhoneSpeaker;
  _enableLogs = widget.enableLogs;
  _targetGainMb = widget.targetGainMb;
  _bassStrength = widget.bassStrength;
  _reverbMix = widget.reverbMix;
    // 录音质量来自持久化，默认高质量（0）
    _recordQuality = 0;
    () async {
      try {
        final prefs = await SharedPreferences.getInstance();
        if (!mounted) return;
        setState(() { _recordQuality = prefs.getInt('recordQuality') ?? 0; });
      } catch (_) {}
    }();
    _loadPkg();
    _sponsorExpanded = widget.initialExpandSponsor;
    // 等待首帧后定位到赞助区域
    if (widget.initialExpandSponsor) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _scrollToSponsor();
      });
    }
  }

  Future<void> _loadPkg() async {
    try {
      final info = await PackageInfo.fromPlatform();
      if (!mounted) return;
      setState(() => _pkg = info);
    } catch (_) {}
  }

  Future<void> _save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('sampleRate', _sampleRate);
    await prefs.setInt('bufferSize', _bufferSize);
    await prefs.setInt('channels', _channels);
    await prefs.setBool('usePhoneSpeaker', _usePhoneSpeaker);
  await prefs.setBool('enableLogs', _enableLogs);
  await prefs.setInt('targetGainMb', _targetGainMb);
  await prefs.setInt('bassStrength', _bassStrength);
  await prefs.setInt('reverbMix', _reverbMix);
  await prefs.setInt('recordQuality', _recordQuality);
    if (mounted) Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('设置'),
        actions: [
          TextButton(onPressed: _save, child: const Text('保存')),
        ],
      ),
      body: ListView(
        controller: _scrollController,
        padding: const EdgeInsets.all(16),
        children: [
          Card(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('主题', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
                  const SizedBox(height: 8),
                  SegmentedButton<int>(
                    segments: const [
                      ButtonSegment<int>(value: 0, label: Text('跟随系统'), icon: Icon(Icons.phone_android)),
                      ButtonSegment<int>(value: 1, label: Text('浅色'), icon: Icon(Icons.light_mode)),
                      ButtonSegment<int>(value: 2, label: Text('深色'), icon: Icon(Icons.dark_mode)),
                    ],
                    selected: { _currentThemeIndex() },
                    onSelectionChanged: (s) async {
                      final v = s.first;
                      final prefs = await SharedPreferences.getInstance();
            await prefs.setInt('themeMode', v);
            appThemeMode.value = (v == 1)
              ? ThemeMode.light
              : (v == 2)
                ? ThemeMode.dark
                : ThemeMode.system;
                      setState(() {});
                    },
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('音频参数', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
                  const SizedBox(height: 12),
                  DropdownButtonFormField<int>(
                    decoration: const InputDecoration(labelText: '采样率'),
                    value: _sampleRate,
                    items: _sampleRates.map((e) => DropdownMenuItem(value: e, child: Text('$e Hz'))).toList(),
                    onChanged: (v) => setState(() => _sampleRate = v ?? _sampleRate),
                  ),
                  const SizedBox(height: 12),
                  DropdownButtonFormField<int>(
                    decoration: const InputDecoration(
                      labelText: '缓冲区大小 (提示项)',
                      helperText: '缓冲区：一次处理的音频帧数。较小=更低延迟但更易卡顿；较大=更稳但延迟增加。\n注：设备仍会按自身最小缓冲为准，本选项仅作“目标提示”。',
                      helperMaxLines: 3,
                    ),
                    value: _bufferSize,
                    items: _bufferSizes.map((e) => DropdownMenuItem(value: e, child: Text('$e 帧'))).toList(),
                    onChanged: (v) => setState(() => _bufferSize = v ?? _bufferSize),
                  ),
                  const SizedBox(height: 12),
                  DropdownButtonFormField<int>(
                    decoration: const InputDecoration(labelText: '声道数'),
                    value: _channels,
                    items: _channelCounts
                        .map((e) => DropdownMenuItem(value: e, child: Text(e == 1 ? '单声道' : '双声道')))
                        .toList(),
                    onChanged: (v) => setState(() => _channels = v ?? _channels),
                  ),
                  const SizedBox(height: 8),
                  Builder(builder: (context) {
                    final cs = Theme.of(context).colorScheme;
                    return Text(
                      '说明: 当前实现使用 PCM 16-bit 单声道直通，部分设备上 48kHz/44.1kHz 表现更佳。',
                      style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                    );
                  }),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          Card(
            child: SwitchListTile(
              title: const Text('使用手机扬声器'),
              subtitle: const Text('关闭以遵循系统媒体路由(如蓝牙音箱/AUX)。'),
              value: _usePhoneSpeaker,
              onChanged: (v) => setState(() => _usePhoneSpeaker = v),
            ),
          ),
          const SizedBox(height: 12),
          Card(
            child: SwitchListTile(
              title: const Text('启用调试日志'),
              subtitle: const Text('关闭可显著降低界面卡顿与发热；更改后重新开始直通生效。'),
              value: _enableLogs,
              onChanged: (v) => setState(() => _enableLogs = v),
            ),
          ),
          const SizedBox(height: 12),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
      const Text('录制渲染音效', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      const Text('增益'),
                      Expanded(
                        child: Slider(
                          min: 0,
                          max: 2400, // 最高 +24dB（谨慎使用）
                          divisions: 24,
                          value: _targetGainMb.toDouble(),
                          label: '${(_targetGainMb/100).toStringAsFixed(1)} dB',
                          onChanged: (v) => setState(() => _targetGainMb = v.round()),
                        ),
                      ),
                      SizedBox(width: 52, child: Text('${(_targetGainMb/100).toStringAsFixed(1)} dB')),
                    ],
                  ),
                  Row(
                    children: [
                      const Text('低频'),
                      Expanded(
                        child: Slider(
                          min: 0,
                          max: 1000,
                          divisions: 20,
                          value: _bassStrength.toDouble(),
                          label: '${_bassStrength}',
                          onChanged: (v) => setState(() => _bassStrength = v.round()),
                        ),
                      ),
                      SizedBox(width: 52, child: Text('$_bassStrength')),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      const Text('混响'),
                      Expanded(
                        child: Slider(
                          min: 0,
                          max: 1000,
                          divisions: 20,
                          value: _reverbMix.toDouble(),
                          label: '${(_reverbMix/10).round()}%',
                          onChanged: (v) => setState(() => _reverbMix = v.round()),
                        ),
                      ),
                      SizedBox(width: 52, child: Text('${(_reverbMix/10).round()}%')),
                    ],
                  ),
                  const Text('说明：这些音效作用于“输入音频”（麦克风与保存的录音），用于录制时的渲染效果；播放端将自动避免重复叠加。'),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('录音质量', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
                  const SizedBox(height: 8),
                  SegmentedButton<int>(
                    segments: const [
                      ButtonSegment<int>(value: 0, label: Text('高'), icon: Icon(Icons.high_quality)),
                      ButtonSegment<int>(value: 1, label: Text('中'), icon: Icon(Icons.hd)),
                      ButtonSegment<int>(value: 2, label: Text('低'), icon: Icon(Icons.low_priority)),
                    ],
                    selected: {_recordQuality},
                    onSelectionChanged: (s) => setState(() => _recordQuality = s.first),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    _recordQuality == 0
                      ? '高：按当前采样率保存（文件较大）。'
                      : (_recordQuality == 1
                          ? '中：约 1/2 码率（例如 48kHz → 24kHz）。'
                          : '低：约 1/4 码率（例如 48kHz → 12kHz）。'),
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          // 赞助与支持
          Card(
            key: _sponsorKey,
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Expanded(child: Text('赞助与支持', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600))),
                      IconButton(
                        tooltip: _sponsorExpanded ? '收起' : '展开',
                        icon: Icon(_sponsorExpanded ? Icons.expand_less : Icons.expand_more),
                        onPressed: () => setState(() => _sponsorExpanded = !_sponsorExpanded),
                      ),
                    ],
                  ),
                  AnimatedSwitcher(
                    duration: const Duration(milliseconds: 200),
                    switchInCurve: Curves.easeOut,
                    switchOutCurve: Curves.easeIn,
                    transitionBuilder: (child, anim) => SizeTransition(sizeFactor: anim, axisAlignment: -1, child: child),
                    child: !_sponsorExpanded
                        ? const SizedBox.shrink()
                        : Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const SizedBox(height: 8),
                              Wrap(
                                spacing: 12,
                                runSpacing: 12,
                                children: const [
                                  _SponsorTile(asset: 'assets/sponsor/IMG_3013.JPG'),
                                  _SponsorTile(asset: 'assets/sponsor/IMG_3014.JPG'),
                                ],
                              ),
                              const SizedBox(height: 8),
                              // PayPal 链接（可复制，不可修改）
                              _PaypalBlock(url: 'https://paypal.me/WONGSANG0414'),
                              const SizedBox(height: 8),
                              Text('感谢支持！', style: Theme.of(context).textTheme.bodySmall),
                            ],
                          ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          // 关于
          Card(
            child: ListTile(
              leading: const Icon(Icons.info_outline),
              title: const Text('关于'),
              subtitle: Text(
                _pkg == null
                    ? '加载中…'
                    : '${_pkg!.appName}  v${_pkg!.version}+${_pkg!.buildNumber}\n作者：fshyx',
              ),
              onTap: () {
                final info = _pkg;
                showAboutDialog(
                  context: context,
                  applicationIcon: const Icon(Icons.hearing),
                  applicationName: info?.appName ?? '手机麦克风',
                  applicationVersion: info == null ? '' : '${info.version}+${info.buildNumber}',
                  children: [
                    const Text('作者：fshyx'),
                    const SizedBox(height: 8),
                    const Text('说明：本应用用于将手机麦克风以低延迟回放到输出设备，并支持录音与基础音效。'),
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  void _scrollToSponsor() {
    final ctx = _sponsorKey.currentContext;
    if (ctx == null) return;
    Scrollable.ensureVisible(
      ctx,
      duration: const Duration(milliseconds: 300),
      curve: Curves.easeOut,
      alignment: 0.1,
    );
  }

  int _currentThemeIndex() {
    if (appThemeMode.value == ThemeMode.light) return 1;
    if (appThemeMode.value == ThemeMode.dark) return 2;
    return 0;
  }
}

class _SponsorTile extends StatelessWidget {
  const _SponsorTile({required this.asset});
  final String asset;
  @override
  Widget build(BuildContext context) {
    final border = RoundedRectangleBorder(borderRadius: BorderRadius.circular(12));
    return InkWell(
      onTap: () => _openPreview(context),
      borderRadius: BorderRadius.circular(12),
      child: Ink(
        width: 160,
        height: 160,
        decoration: ShapeDecoration(shape: border, color: Theme.of(context).colorScheme.surfaceContainerHighest),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: Image.asset(
            asset,
            fit: BoxFit.cover,
            errorBuilder: (c, e, st) => Center(
              child: Column(mainAxisSize: MainAxisSize.min, children: const [
                Icon(Icons.image_not_supported_outlined),
                SizedBox(height: 4),
                Text('图片未找到', style: TextStyle(fontSize: 12)),
              ]),
            ),
          ),
        ),
      ),
    );
  }

  void _openPreview(BuildContext context) {
    showDialog(
      context: context,
      barrierColor: Colors.black87,
      builder: (_) => GestureDetector(
        onTap: () => Navigator.of(context).pop(),
        child: Container(
          color: Colors.black,
          alignment: Alignment.center,
          child: InteractiveViewer(
            minScale: 0.5,
            maxScale: 4,
            child: Image.asset(asset, fit: BoxFit.contain),
          ),
        ),
      ),
    );
  }
}

class _PaypalBlock extends StatelessWidget {
  const _PaypalBlock({required this.url});
  final String url;
  @override
  Widget build(BuildContext context) {
    final controller = TextEditingController(text: url);
    // 确保为只读展示，不弹出键盘
    return Row(
      children: [
        Expanded(
          child: TextField(
            controller: controller,
            readOnly: true,
            enableInteractiveSelection: true,
            decoration: const InputDecoration(
              labelText: 'PayPal',
              hintText: '赞助链接',
              border: OutlineInputBorder(),
              isDense: true,
            ),
          ),
        ),
        const SizedBox(width: 8),
        IconButton(
          tooltip: '复制',
          icon: const Icon(Icons.copy),
          onPressed: () async {
            await Clipboard.setData(ClipboardData(text: url));
            // ignore: use_build_context_synchronously
            ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('已复制')));
          },
        ),
      ],
    );
  }
}

class RecordingsPage extends StatefulWidget {
  const RecordingsPage({super.key, required this.recordingsDir});
  final Directory recordingsDir;

  @override
  State<RecordingsPage> createState() => _RecordingsPageState();
}

class _RecordingsPageState extends State<RecordingsPage> {
  final _player = PlayerStream();
  List<File> _files = const [];
  bool _loading = true;
  String? _playingPath;
  bool _cancelPlayback = false; // 请求终止当前播放
  bool _paused = false;         // 是否处于暂停
  double _progress = 0.0; // 0..1 进度
  Duration _duration = Duration.zero;
  Duration _position = Duration.zero;
  Uint8List? _cachedData; // 缓存当前播放的 PCM 数据
  int _sampleRate = 48000; // 当前播放文件使用的采样率
  // _internalSeek 已不再需要（通过可恢复循环与 reset 实现）：移除
  // 新的流控制：单一可恢复的发送循环
  int _cursor = 0; // 当前发送位置（字节）
  bool _streamActive = false; // 是否有发送循环在运行
  bool _seekPending = false;  // 存在待处理的跳转（游标已更新）
  Completer<void>? _wake;     // 用于唤醒暂停/等待中的循环
  bool _seeking = false;
  bool _dragging = false; // 拖动中，避免循环回写导致闪烁
  DateTime _lastUi = DateTime.fromMillisecondsSinceEpoch(0);
  int _lastQueuedBytes = 0; // 最近一次原生写队列字节数（用于位置估算）

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    setState(() => _loading = true);
    final exists = await widget.recordingsDir.exists();
    final files = <File>[];
    if (exists) {
      await for (final ent in widget.recordingsDir.list()) {
        if (ent is File && ent.path.toLowerCase().endsWith('.wav')) files.add(ent);
      }
      files.sort((a, b) => (b.statSync().modified).compareTo(a.statSync().modified));
    }
    if (!mounted) return;
    setState(() {
      _files = files;
      _loading = false;
    });
  }

  Future<void> _delete(File f) async {
    final wasPlaying = _playingPath == f.path;
    if (wasPlaying) await _stopPlayback();
    try {
      if (await f.exists()) await f.delete();
    } catch (_) {}
    await _refresh();
  }

  Future<void> _rename(File f) async {
    final dir = f.parent;
    final oldName = f.path.split('/').last;
    final controller = TextEditingController(text: oldName);
    final newName = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('重命名'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(hintText: '输入新文件名（含扩展名 .wav）'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          TextButton(onPressed: () => Navigator.pop(ctx, controller.text.trim()), child: const Text('确定')),
        ],
      ),
    );
    if (newName == null) return;
    if (newName.isEmpty || !newName.toLowerCase().endsWith('.wav')) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('文件名不能为空且须以 .wav 结尾')));
      return;
    }
    final target = File('${dir.path}/$newName');
    if (await target.exists()) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('同名文件已存在')));
      return;
    }
    try {
      await f.rename(target.path);
      if (_playingPath == f.path) {
        // 更新播放中的路径
        setState(() { _playingPath = target.path; });
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('重命名失败: $e')));
      }
    }
    await _refresh();
  }

  Future<void> _stopPlayback() async {
  _cancelPlayback = true;
  _streamActive = false;
  try { _wake?.complete(); } catch (_) {}
  _wake = null;
  await _player.stop();
  if (!mounted) return;
  setState(() { _playingPath = null; _paused = false; });
  }

  Future<void> _play(File f) async {
    if (_playingPath == f.path) {
      // 切换暂停/继续
      if (_paused) {
        // 若已在文件末尾（或越界），从当前进度条位置或起点重新开始
        final data = _cachedData;
        if (data != null && _cursor >= data.length) {
          final target = (_duration.inMilliseconds == 0)
              ? 0
              : ((_duration.inMilliseconds * _progress).round() * _sampleRate ~/ 1000) * 2;
          _cursor = target.clamp(0, data.length);
          try { await _player.reset(); } catch (_) {}
        }
        await _player.resume();
        setState(() => _paused = false);
        // 若没有发送循环在跑（例如此前已结束），从当前游标继续
        if (!_streamActive) {
          _startStreamingLoop();
        } else {
          _wakeStreamer();
        }
      } else {
        await _player.pause();
        setState(() => _paused = true);
      }
      return;
    }
    // Stop any current playback
    await _stopPlayback();
    try {
      final bytes = await f.readAsBytes();
      if (bytes.length < 44) return;
      int _le16(int off) => bytes[off] | (bytes[off + 1] << 8);
      int _le32(int off) => bytes[off] | (bytes[off + 1] << 8) | (bytes[off + 2] << 16) | (bytes[off + 3] << 24);
  final channels = _le16(22);
  final sampleRate = _le32(24);
      final bitsPerSample = _le16(34);
      if (bitsPerSample != 16 || channels != 1) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('不支持的WAV格式: ${channels}ch / ${bitsPerSample}bit')),
          );
        }
        return;
      }
  final data = bytes.sublist(44);
  _cachedData = data; _sampleRate = sampleRate;
  _duration = Duration(milliseconds: ((data.length / 2) / sampleRate * 1000).round());
  await _player.initialize(sampleRate: sampleRate, showLogs: false, useMedia: true);
  await _player.usePhoneSpeaker(false); // 默认媒体音（系统路由）
      await _player.start();
      if (!mounted) return;
      setState(() {
        _playingPath = f.path;
        _cancelPlayback = false;
        _paused = false;
        _progress = 0;
        _position = Duration.zero;
      });
      // 初始化游标并启动可恢复的发送循环
      _cursor = 0;
      _seekPending = true; // 让循环从头对齐
      _startStreamingLoop();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('播放失败: $e')));
      }
    } finally {
      // 不在此处统一 stop；改由 _stopPlayback 或自然播完处理
    }
  }

  Future<void> _seekTo(double progress) async {
    if (_cachedData == null || _playingPath == null) return;
    if (_seeking) return;
    _seeking = true;
  // 通过可恢复发送循环处理 seek，无需额外 finally 标记
    final data = _cachedData!;
    final sr = _sampleRate;
    final totalFrames = data.length ~/ 2;
    final targetFrame = (totalFrames * progress.clamp(0, 1)).round();
    final byteOffset = targetFrame * 2;
    _cursor = byteOffset;
    _seekPending = true;
    // 重置底层播放器缓冲，准备从新位置播放
    try { await _player.reset(); } catch (_) {}
    if (!mounted) { _seeking = false; return; }
    setState(() {
      _progress = progress.clamp(0, 1);
      _position = Duration(milliseconds: (targetFrame * 1000 / sr).round());
    });
    // 若未暂停，确保发送循环在运行；否则保持暂停，待恢复再继续从新位置播放
    if (!_paused && !_streamActive) {
      _startStreamingLoop();
    }
    _wakeStreamer();
    _seeking = false;
  }

  // 启动/维持单一发送循环：可被暂停/继续/跳转唤醒
  void _startStreamingLoop() {
    if (_streamActive) { _wakeStreamer(); return; }
    final data = _cachedData;
    if (data == null) return;
    final sr = _sampleRate;
    _streamActive = true;
    const int chunk = 1024; // 更小的块以提升拖动后的恢复速度
    // 基于队列字节数的水位线（毫秒）：低水位40ms，高水位120ms
    final int bytesPerMs = (sr * 2) ~/ 1000; // PCM16 mono: 每毫秒字节数
    final int lowWaterBytes = bytesPerMs * 40;
    final int highWaterBytes = bytesPerMs * 120;
  () async {
      try {
        while (!_cancelPlayback) {
          // 暂停：等待恢复或被取消/跳转
          if (_paused) {
            await _waitWake();
            continue;
          }
          if (_seekPending) {
            _seekPending = false;
            // 已在 _seekTo 中 reset 过播放器，这里只需从新游标继续
          }
          if (_cursor >= data.length) {
            // EOF：不立刻结束，平滑动画到终点；根据剩余队列估算需要的出声时间
            final bytesPerMs = (sr * 2) / 1000.0; // PCM16 mono
            final drainMs = _lastQueuedBytes <= 0 ? 0 : (_lastQueuedBytes / bytesPerMs).round();
            final waitMs = (drainMs + 80).clamp(0, 1200); // 小幅余量，避免掐尾
            if (waitMs > 0 && mounted && !_paused && !_cancelPlayback) {
              // 起始位置（基于“已投喂-队列”估算）
              final startPlayedBytes = (_cursor - _lastQueuedBytes).clamp(0, data.length);
              final startMs = (((startPlayedBytes / 2) * 1000) / sr).round();
              final endMs = _duration.inMilliseconds;
              final start = DateTime.now();
              while (mounted && !_paused && !_cancelPlayback) {
                final elapsed = DateTime.now().difference(start).inMilliseconds;
                if (elapsed >= waitMs) break;
                final curMs = (startMs + ((endMs - startMs) * elapsed / waitMs)).clamp(0, endMs).round();
                if (!_dragging) {
                  setState(() {
                    _position = Duration(milliseconds: curMs);
                    _progress = endMs == 0 ? 0 : curMs / endMs;
                  });
                }
                await Future.delayed(const Duration(milliseconds: 16));
              }
            }
            break;
          }
          final end = (_cursor + chunk < data.length) ? _cursor + chunk : data.length;
          final part = Uint8List.sublistView(data, _cursor, end);
          _cursor = end;
          final queued = await _player.writeChunk(part);
          _lastQueuedBytes = queued;
          // 根据原生写队列的字节数进行自适应背压，避免时而堆积/时而饿死导致卡顿。
          if (queued > highWaterBytes) {
            // 队列偏满：让出更久时间给原生线程消化
            await Future.delayed(const Duration(milliseconds: 8));
          } else if (queued > lowWaterBytes) {
            // 保持温和节奏
            await Future.delayed(const Duration(milliseconds: 3));
          } else {
            // 队列较空：不强制延迟，最多让出一次事件循环，保证持续供给
            await Future<void>.delayed(Duration.zero);
          }
          if (!mounted) continue;
          // 节流 UI 刷新且在非拖动时更新，避免拖动闪烁
      final now = DateTime.now();
      if (!_dragging && now.difference(_lastUi).inMilliseconds >= 16) {
            _lastUi = now;
            setState(() {
        // 用“已投喂-待播放队列”估算已播放字节，视觉更顺滑
        final playedBytes = (_cursor - _lastQueuedBytes).clamp(0, data.length);
        final playedFrames = playedBytes ~/ 2;
              _position = Duration(milliseconds: ((playedFrames * 1000) / sr).round());
              _progress = _duration.inMilliseconds == 0 ? 0 : _position.inMilliseconds / _duration.inMilliseconds;
            });
          }
        }
      } finally {
        _streamActive = false;
        // 若自然结束（未取消），将播放器置为“已暂停”状态，保留控件，便于拖回或直接重播
        if (!_cancelPlayback && mounted) {
          // 不立即调用 pause，避免截断尾部缓冲；仅更新 UI 为已结束
          setState(() {
            _paused = true;
            _position = _duration;
            _progress = _duration.inMilliseconds == 0 ? 0 : 1.0;
          });
        }
      }
    }();
  }

  Future<void> _waitWake() async {
    if (_wake == null || _wake!.isCompleted) {
      _wake = Completer<void>();
    }
    try { await _wake!.future; } catch (_) {}
  }

  void _wakeStreamer() {
    try { _wake?.complete(); } catch (_) {}
    _wake = null;
  }

  Future<_WavInfo?> _probe(File f) async {
    try {
      final bytes = await f.openRead(0, 48).fold<BytesBuilder>(BytesBuilder(), (b, d) { b.add(d); return b; });
      final hdr = bytes.toBytes();
      if (hdr.length < 44) return null;
      int _le16(int off) => hdr[off] | (hdr[off + 1] << 8);
      int _le32(int off) => hdr[off] | (hdr[off + 1] << 8) | (hdr[off + 2] << 16) | (hdr[off + 3] << 24);
      final channels = _le16(22);
      final sampleRate = _le32(24);
      final bitsPerSample = _le16(34);
      final fileLen = await f.length();
      final dataBytes = fileLen - 44;
      final frames = (bitsPerSample == 0) ? 0 : (dataBytes ~/ (channels * (bitsPerSample ~/ 8)));
      final durationSec = sampleRate == 0 ? 0.0 : frames / sampleRate;
      return _WavInfo(sampleRate: sampleRate, channels: channels, bitsPerSample: bitsPerSample, durationSec: durationSec);
    } catch (_) {
      return null;
    }
  }

  @override
  void dispose() {
  _stopPlayback();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: const Text('录音列表'),
        // 将刷新按钮放到 AppBar，避免页面内重复标题/按钮
        actions: [
          IconButton(
            tooltip: '刷新',
            onPressed: _refresh,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: _loading
              ? const Center(child: CircularProgressIndicator())
              : _files.isEmpty
                  ? const Center(child: Text('暂无录音'))
                  : ListView.separated(
                      // 作为页面主滚动视图，确保可向下滑动查看更多历史录音
                      physics: const BouncingScrollPhysics(),
                      itemCount: _files.length,
                      separatorBuilder: (_, __) => SizedBox(height: AppUI.gap),
                      itemBuilder: (context, index) {
                        final f = _files[index];
                        final name = f.path.split('/').last;
                        final modified = f.statSync().modified;
                        final sizeStr = _fmtSize(f.lengthSync());
                        return FutureBuilder<_WavInfo?>(
                          future: _probe(f),
                          builder: (context, snap) {
                            final info = snap.data;
                            final sub = info == null
                                ? '未知格式 • $sizeStr'
                                : '${info.channels}ch ${info.bitsPerSample}bit • ${info.sampleRate}Hz • ${info.durationString()} • $sizeStr';
                            final playing = _playingPath == f.path;
                            return Card(
                              clipBehavior: Clip.antiAlias,
                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(AppUI.radius)),
                              child: Padding(
                                padding: AppUI.sectionPadding,
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Row(
                                      children: [
                                        Icon(playing ? Icons.equalizer : Icons.music_note, color: playing ? cs.primary : null),
                                        const SizedBox(width: 8),
                                        Expanded(child: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis)),
                                        IconButton(
                                          tooltip: playing ? (_paused ? '继续' : '暂停') : '播放',
                                          icon: Icon(playing ? (_paused ? Icons.play_arrow : Icons.pause) : Icons.play_arrow),
                                          onPressed: () => _play(f),
                                        ),
                                        IconButton(
                                          tooltip: '重命名',
                                          icon: const Icon(Icons.edit_outlined),
                                          onPressed: () => _rename(f),
                                        ),
                                        IconButton(
                                          tooltip: '删除',
                                          icon: const Icon(Icons.delete_outline),
                                          onPressed: () => _delete(f),
                                        ),
                                      ],
                                    ),
                                    const SizedBox(height: 6),
                                    Text('${modified.toLocal()}\n$sub', style: Theme.of(context).textTheme.bodySmall),
                                    AnimatedSwitcher(
                                      duration: const Duration(milliseconds: 200),
                                      switchInCurve: Curves.easeOut,
                                      switchOutCurve: Curves.easeIn,
                                      transitionBuilder: (child, anim) => SizeTransition(
                                        sizeFactor: anim,
                                        axisAlignment: -1.0,
                                        child: FadeTransition(opacity: anim, child: child),
                                      ),
                                      child: !playing
                                          ? const SizedBox.shrink()
                                          : Padding(
                                              key: const ValueKey('playing-controls'),
                                              padding: const EdgeInsets.only(top: 8),
                                              child: Row(
                                                children: [
                                                  Text(_posStr(_position)),
                                                  const SizedBox(width: 8),
                                                  Expanded(
                                                    child: Slider(
                                                      min: 0,
                                                      max: 1,
                                                      value: _progress.clamp(0, 1),
                                                      onChanged: (v) {
                                                        // 拖动时即时更新 UI，释放后再实际跳转
                                                        setState(() {
                                                          _dragging = true;
                                                          _progress = v;
                                                          final ms = (_duration.inMilliseconds * v).round();
                                                          _position = Duration(milliseconds: ms);
                                                        });
                                                      },
                                                      onChangeEnd: (v) {
                                                        _seekTo(v);
                                                        setState(() { _dragging = false; });
                                                      },
                                                    ),
                                                  ),
                                                  const SizedBox(width: 8),
                                                  Text(_posStr(_duration)),
                                                ],
                                              ),
                                            ),
                                    ),
                                  ],
                                ),
                              ),
                            );
                          },
                        );
                      },
                    ),
        ),
      ),
    );
  }

  // 文件大小格式化：B/KB/MB（保留1位小数）
  String _fmtSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    final kb = bytes / 1024.0;
    if (kb < 1024) return '${kb.toStringAsFixed(1)} KB';
    final mb = kb / 1024.0;
    return '${mb.toStringAsFixed(1)} MB';
  }

  // 工具：将时长格式化为 mm:ss
  String _posStr(Duration d) {
    final total = d.inSeconds;
    final m = (total ~/ 60).toString().padLeft(2, '0');
    final s = (total % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }
}

class _WavInfo {
  _WavInfo({required this.sampleRate, required this.channels, required this.bitsPerSample, required this.durationSec});
  final int sampleRate;
  final int channels;
  final int bitsPerSample;
  final double durationSec;
  String durationString() {
    final d = durationSec.isNaN ? 0.0 : durationSec;
    final sec = d.round();
    final m = (sec ~/ 60).toString().padLeft(2, '0');
    final s = (sec % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }
}

// Top-level WAV helpers (shared by pages)
Uint8List _buildWav(Uint8List pcmBytes, {required int sampleRate, required int channels, required int bitsPerSample}) {
  final byteRate = sampleRate * channels * (bitsPerSample ~/ 8);
  final blockAlign = channels * (bitsPerSample ~/ 8);
  final dataSize = pcmBytes.length;
  final totalSize = 44 + dataSize;
  final buffer = BytesBuilder(copy: false);
  buffer.add([0x52, 0x49, 0x46, 0x46]); // 'RIFF'
  buffer.add(_le32Bytes(totalSize - 8));
  buffer.add([0x57, 0x41, 0x56, 0x45]); // 'WAVE'
  buffer.add([0x66, 0x6D, 0x74, 0x20]); // 'fmt '
  buffer.add(_le32Bytes(16)); // PCM
  buffer.add(_le16Bytes(1)); // AudioFormat=1
  buffer.add(_le16Bytes(channels));
  buffer.add(_le32Bytes(sampleRate));
  buffer.add(_le32Bytes(byteRate));
  buffer.add(_le16Bytes(blockAlign));
  buffer.add(_le16Bytes(bitsPerSample));
  buffer.add([0x64, 0x61, 0x74, 0x61]); // 'data'
  buffer.add(_le32Bytes(dataSize));
  buffer.add(pcmBytes);
  return buffer.toBytes();
}

List<int> _le16Bytes(int v) => [v & 0xFF, (v >> 8) & 0xFF];
List<int> _le32Bytes(int v) => [v & 0xFF, (v >> 8) & 0xFF, (v >> 16) & 0xFF, (v >> 24) & 0xFF];

/// 调试日志页面：
/// - 通过插件的日志事件源进行订阅
/// - 使用缓冲+定时批量刷新，避免频繁 setState
/// - 懒加载渲染，最多保留固定行数
class LogsPage extends StatefulWidget {
  const LogsPage({super.key});
  @override
  State<LogsPage> createState() => _LogsPageState();
}

class _LogsPageState extends State<LogsPage> {
  // 可视化日志列表（用于 ListView.builder），按上限裁剪
  final List<String> _logs = <String>[];
  // 后台缓冲区：事件线程将日志先放入此处，再由定时器批量合并到 _logs
  final List<String> _buffer = <String>[];
  static const int _maxLines = 300; // 保留的最大行数
  static const int _flushMs = 200; // 刷新节流间隔（毫秒）
  StreamSubscription? _sub;
  Timer? _flushTimer;
  bool _paused = false; // 暂停接收（不清理已显示）
  bool _logEnabled = false; // 是否启用了日志（从设置读取）
  Future<void> _enableLogsNow() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('enableLogs', true);
    _sub?.cancel();
    _flushTimer?.cancel();
    _logs.clear();
    _buffer.clear();
    await _loadPrefAndMaybeSubscribe();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('已启用调试日志，开始一次直通可看到更多日志')),
    );
  }

  @override
  void initState() {
    super.initState();
    _loadPrefAndMaybeSubscribe();
  }

  Future<void> _loadPrefAndMaybeSubscribe() async {
    final prefs = await SharedPreferences.getInstance();
    final enabled = prefs.getBool('enableLogs') ?? false;
    setState(() => _logEnabled = enabled);
    if (!enabled) return;
    // 订阅插件日志事件（Map {event, data}），仅提取 data 字段作为文本
    _sub = SoundStream().logs.listen((e) {
      if (_paused) return; // 暂停时忽略新日志
      if (e is Map) {
        final msg = e['data']?.toString() ?? '';
        if (msg.isNotEmpty) {
          _buffer.add(msg);
        }
      }
    });
    // 定时批量刷新到 UI，避免每条日志都触发 setState
    _flushTimer = Timer.periodic(const Duration(milliseconds: _flushMs), (_) {
      if (!mounted || _buffer.isEmpty) return;
      final take = List<String>.from(_buffer);
      _buffer.clear();
      setState(() {
        _logs.addAll(take);
        final overflow = _logs.length - _maxLines;
        if (overflow > 0) {
          _logs.removeRange(0, overflow);
        }
      });
    });
  }

  @override
  void dispose() {
    _sub?.cancel();
    _flushTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: const Text('调试日志'),
        actions: [
          // 设置入口
          IconButton(
            tooltip: '设置',
            onPressed: () async {
              // 读取现有偏好并打开设置页
              final prefs = await SharedPreferences.getInstance();
              final sampleRate = prefs.getInt('sampleRate') ?? 48000;
              final bufferSize = prefs.getInt('bufferSize') ?? 256;
              final channels = prefs.getInt('channels') ?? 1;
              final usePhoneSpeaker = prefs.getBool('usePhoneSpeaker') ?? false;
              final enableLogs = prefs.getBool('enableLogs') ?? false;
              if (!mounted) return;
      await Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => SettingsPage(
                    sampleRate: sampleRate,
                    bufferSize: bufferSize,
                    channels: channels,
                    usePhoneSpeaker: usePhoneSpeaker,
                    enableLogs: enableLogs,
        targetGainMb: prefs.getInt('targetGainMb') ?? 600,
        bassStrength: prefs.getInt('bassStrength') ?? 0,
        reverbMix: prefs.getInt('reverbMix') ?? 0,
                  ),
                ),
              );
              // 返回后刷新开关状态
              _sub?.cancel();
              _flushTimer?.cancel();
              _logs.clear();
              _buffer.clear();
              _loadPrefAndMaybeSubscribe();
            },
            icon: const Icon(Icons.settings),
          ),
          // 暂停/继续
          IconButton(
            tooltip: _paused ? '继续显示' : '暂停接收',
            onPressed: () => setState(() => _paused = !_paused),
            icon: Icon(_paused ? Icons.play_arrow : Icons.pause),
          ),
          // 清空
          IconButton(
            tooltip: '清空',
            onPressed: () => setState(() => _logs.clear()),
            icon: const Icon(Icons.delete_outline),
          ),
        ],
      ),
      body: !_logEnabled
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.info_outline),
                    const SizedBox(height: 8),
                    const Text('调试日志已关闭。可以一键启用，或前往设置中开启。'),
                    const SizedBox(height: 12),
                    FilledButton(
                      onPressed: _enableLogsNow,
                      child: const Text('一键启用调试日志'),
                    ),
                  ],
                ),
              ),
            )
          : Column(
              children: [
                // 顶部状态提示（更清晰的“接收/暂停”说明）
                Container(
                  width: double.infinity,
                  color: cs.surfaceContainerHighest,
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  child: Text(
                    _paused ? '状态：已暂停显示（点右上角▶继续）' : '状态：接收中（右上角可暂停）',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
                Expanded(
                  child: Container(
                    color: cs.surfaceContainerHighest,
                    child: ListView.builder(
                      padding: const EdgeInsets.all(12),
                      itemCount: _logs.length,
                      itemBuilder: (context, index) {
                        // 单行日志，允许溢出省略，等宽字体便于阅读
                        return Padding(
                          padding: const EdgeInsets.symmetric(vertical: 2),
                          child: Text(
                            _logs[index],
                            style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                            maxLines: 4,
                            overflow: TextOverflow.ellipsis,
                          ),
                        );
                      },
                    ),
                  ),
                ),
              ],
            ),
    );
  }
}
