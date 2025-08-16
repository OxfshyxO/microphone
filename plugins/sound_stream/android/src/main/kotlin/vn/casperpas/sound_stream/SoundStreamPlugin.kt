package vn.casperpas.sound_stream

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.media.*
import android.media.audiofx.AcousticEchoCanceler
import android.media.audiofx.AutomaticGainControl
import android.media.audiofx.NoiseSuppressor
import android.media.audiofx.BassBoost
import android.media.audiofx.LoudnessEnhancer
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.annotation.NonNull
import androidx.core.app.ActivityCompat
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.MethodChannel.MethodCallHandler
import io.flutter.plugin.common.MethodChannel.Result

class SoundStreamPlugin : FlutterPlugin, MethodCallHandler, ActivityAware {
    private lateinit var methodChannel: MethodChannel
    private lateinit var eventChannel: EventChannel
    private var applicationContext: Context? = null

    private var recorder: AudioRecord? = null
    private var player: AudioTrack? = null

    private var sampleRate: Int = 16000
    private var recorderBufferSize: Int = 0
    private var playerBufferSize: Int = 0
    private var playerUsageMedia: Boolean = false
    private var nativeLoopback: Boolean = false
    private var recordingToFile: Boolean = false

    private var eventSink: EventChannel.EventSink? = null

    private var recordingThread: Thread? = null
    private var isRecording = false

    private var logging: Boolean = false
    private var preferSpeaker: Boolean = false
    private var previousAudioMode: Int = AudioManager.MODE_NORMAL
    private var uiEmitIntervalMs: Int = 16 // 0 = no throttle
    private var maxEmitBytes: Int = 1024 // when not recording, limit PCM bytes sent upward
    // 播放端音效
    private var loudness: LoudnessEnhancer? = null
    private var bassBoost: BassBoost? = null
    private var targetGainMb: Int = 0 // 目标增益（毫贝，1000mB = 10dB）
    private var bassStrength: Int = 0 // 0..1000

    override fun onAttachedToEngine(@NonNull binding: FlutterPlugin.FlutterPluginBinding) {
        applicationContext = binding.applicationContext
        methodChannel = MethodChannel(binding.binaryMessenger, "vn.casperpas.sound_stream:methods")
        methodChannel.setMethodCallHandler(this)
        eventChannel = EventChannel(binding.binaryMessenger, "vn.casperpas.sound_stream:events")
        eventChannel.setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                eventSink = events
            }
            override fun onCancel(arguments: Any?) {
                eventSink = null
            }
        })
    }

    override fun onDetachedFromEngine(@NonNull binding: FlutterPlugin.FlutterPluginBinding) {
        stopRecordingInternal()
        stopPlayerInternal()
        methodChannel.setMethodCallHandler(null)
        applicationContext = null
    }
    private var commModeUsers: Int = 0
    private val mainHandler = Handler(Looper.getMainLooper())

    // 播放端写入队列与工作线程（避免在平台线程上循环写入导致丢帧/卡顿）
    private val writeQueue: ArrayDeque<ByteArray> = ArrayDeque()
    private var queuedBytes: Int = 0
    private val MAX_QUEUE_BYTES: Int = 512 * 1024 // 队列上限，防止累计延迟
    @Volatile private var writing: Boolean = false
    private var writeThread: Thread? = null

    private fun log(msg: String) {
        if (logging) {
            Log.d("SoundStream", msg)
            val map: MutableMap<String, Any> = HashMap()
            map["name"] = "log"
            map["data"] = msg
            // 事件统一切到主线程派发，降低偶发崩溃概率
            mainHandler.post { eventSink?.success(map) }
        }
    }

    private fun postEvent(name: String, data: Any?) {
        val map: MutableMap<String, Any?> = HashMap()
        map["name"] = name
        if (data != null) map["data"] = data
        mainHandler.post { eventSink?.success(map) }
    }
    override fun onMethodCall(@NonNull call: MethodCall, @NonNull result: Result) {
        when (call.method) {
            "setEmitIntervalMs" -> {
                uiEmitIntervalMs = (call.argument<Int>("ms") ?: 16).coerceAtLeast(0)
                log("uiEmitIntervalMs=$uiEmitIntervalMs")
                result.success(null)
            }
            "setMaxEmitBytes" -> {
                maxEmitBytes = (call.argument<Int>("bytes") ?: 1024).coerceAtLeast(128)
                log("maxEmitBytes=$maxEmitBytes")
                result.success(null)
            }
            "setRecordingToFile" -> {
                recordingToFile = call.argument<Boolean>("value") ?: false
                log("recordingToFile=$recordingToFile")
                result.success(null)
            }
            "setNativeLoopback" -> {
                nativeLoopback = call.argument<Boolean>("enabled") ?: false
                log("nativeLoopback=$nativeLoopback")
                result.success(null)
            }
            "initializeRecorder" -> {
                // 覆盖日志开关，便于从设置中关闭日志
                logging = (call.argument<Boolean>("showLogs") ?: false)
                sampleRate = call.argument<Int>("sampleRate") ?: 16000
                val ok = initRecorder()
                if (ok) {
                    sendStatus("recorderStatus", "Initialized")
                    log("Recorder initialized @${sampleRate}Hz, buf=$recorderBufferSize")
                    result.success(sampleRate)
                } else {
                    log("Recorder init failed")
                    result.error("REC_INIT_FAIL", "Failed to init recorder", null)
                }
            }
            "startRecording" -> {
                if (startRecordingInternal()) {
                    sendStatus("recorderStatus", "Playing")
                    log("Recorder started")
                    result.success(null)
                } else {
                    log("Recorder start failed")
                    result.error("REC_START_FAIL", "Failed to start recording", null)
                }
            }
            "stopRecording" -> {
                stopRecordingInternal()
                sendStatus("recorderStatus", "Stopped")
                log("Recorder stopped")
                result.success(null)
            }
            "initializePlayer" -> {
                // 覆盖日志开关，便于从设置中关闭日志
                logging = (call.argument<Boolean>("showLogs") ?: false)
                val req = call.argument<Int>("sampleRate")
                if (req != null && req > 0) sampleRate = req
                playerUsageMedia = call.argument<Boolean>("useMedia") ?: false
                val ok = initPlayer()
                if (ok) {
                    sendStatus("playerStatus", "Initialized")
                    log("Player initialized @${sampleRate}Hz, buf=$playerBufferSize")
                    // Apply preferred device if any
                    applyPreferredDevice()
                    result.success(sampleRate)
                } else {
                    log("Player init failed")
                    result.error("PLY_INIT_FAIL", "Failed to init player", null)
                }
            }
            "resetPlayer" -> {
                val p = player
                if (p != null) {
                    try { p.pause() } catch (_: Exception) {}
                    try { p.flush() } catch (_: Exception) {}
                    try { p.play() } catch (_: Exception) {}
                    // 清空写入队列，避免 Seek 后旧数据残留
                    synchronized(writeQueue) { writeQueue.clear(); queuedBytes = 0 }
                }
                result.success(null)
            }
            "pausePlayer" -> {
                val p = player
                try { p?.pause() } catch (_: Exception) {}
                result.success(null)
            }
            "resumePlayer" -> {
                val p = player
                try { p?.play() } catch (_: Exception) {}
                result.success(null)
            }
            "startPlayer" -> {
                if (startPlayerInternal()) {
                    sendStatus("playerStatus", "Playing")
                    log("Player started")
                    result.success(null)
                } else {
                    log("Player start failed")
                    result.error("PLY_START_FAIL", "Failed to start player", null)
                }
            }
            "stopPlayer" -> {
                stopPlayerInternal()
                sendStatus("playerStatus", "Stopped")
                log("Player stopped")
                result.success(null)
            }
            "writeChunk" -> {
                val data = call.argument<ByteArray>("data")
                if (data != null) {
                    val p = player
                    if (p != null) {
                        // 入队并由后台线程负责写入，避免在平台线程循环写
                        synchronized(writeQueue) {
                            val size = data.size
                            if (nativeLoopback) {
                                // 直通：为保证低延迟，超限时丢弃最旧数据
                                while (queuedBytes + size > MAX_QUEUE_BYTES && !writeQueue.isEmpty()) {
                                    val old = writeQueue.removeFirst()
                                    queuedBytes -= old.size
                                }
                                writeQueue.addLast(data.copyOf())
                                queuedBytes += size
                            } else {
                                // 文件回放：不丢帧，允许队列短时抖动，交由上层根据返回值施加背压
                                writeQueue.addLast(data.copyOf())
                                queuedBytes += size
                            }
                            if (queuedBytes < 0) queuedBytes = 0
                        }
                        result.success(queuedBytes)
                    } else {
                        log("writeChunk ignored: player=null")
                        result.error("NO_PLAYER", "Player not initialized", null)
                    }
                } else result.error("NO_DATA", "No audio data provided", null)
            }
            "usePhoneSpeaker" -> {
                val useSpeaker = call.argument<Boolean>("value") ?: false
                preferSpeaker = useSpeaker
                routeToSpeaker(useSpeaker)
                log("routeToSpeaker=$useSpeaker")
                // Also apply preferred device now if possible
                applyPreferredDevice()
                result.success(null)
            }
            "setEffects" -> {
                // 设置播放端音效：目标增益（mB）与低频强度（0..1000）
                targetGainMb = call.argument<Int>("targetGainMb") ?: 0
                bassStrength = call.argument<Int>("bassStrength") ?: 0
                configureEffectsInternal()
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun configureEffectsInternal() {
        val p = player ?: return
        val session = try { p.audioSessionId } catch (_: Exception) { 0 }
        if (session == 0) return
        try {
            if (loudness == null) loudness = LoudnessEnhancer(session)
            loudness?.apply {
                enabled = targetGainMb != 0
                try { setTargetGain(targetGainMb) } catch (_: Exception) {}
            }
        } catch (_: Exception) {}
        try {
            if (bassBoost == null) bassBoost = BassBoost(0, session)
            bassBoost?.apply {
                enabled = bassStrength > 0
                try { setStrength(bassStrength.toShort()) } catch (_: Exception) {}
            }
        } catch (_: Exception) {}
    }

    private fun hasRecordPermission(ctx: Context?): Boolean {
        if (ctx == null) return false
        return ActivityCompat.checkSelfPermission(ctx, Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED
    }

    private fun initRecorder(): Boolean {
        val ctx = applicationContext ?: return false
        if (!hasRecordPermission(ctx)) return false

        val channelConfig = AudioFormat.CHANNEL_IN_MONO
        val audioFormat = AudioFormat.ENCODING_PCM_16BIT

        // 采样率候选：优先使用请求的，其次 48k/44.1k/16k
        val ratesToTry = linkedSetOf(sampleRate, 48000, 44100, 16000).filter { it > 0 }
        // 音频源候选：先语音识别/通话，其次 MIC/DEFAULT/CAMCORDER（部分设备 MIC 会被系统策略静音）
        val sourcesToTry = intArrayOf(
            MediaRecorder.AudioSource.VOICE_RECOGNITION,
            MediaRecorder.AudioSource.VOICE_COMMUNICATION,
            MediaRecorder.AudioSource.MIC,
            MediaRecorder.AudioSource.DEFAULT,
            MediaRecorder.AudioSource.CAMCORDER,
        )

        fun sourceName(src: Int): String = when (src) {
            MediaRecorder.AudioSource.VOICE_RECOGNITION -> "VOICE_RECOGNITION"
            MediaRecorder.AudioSource.VOICE_COMMUNICATION -> "VOICE_COMMUNICATION"
            MediaRecorder.AudioSource.MIC -> "MIC"
            MediaRecorder.AudioSource.DEFAULT -> "DEFAULT"
            MediaRecorder.AudioSource.CAMCORDER -> "CAMCORDER"
            else -> "SRC_$src"
        }

        // 实际探测：创建 -> start -> 连续读取若干次，判定是否非全零
        for (rate in ratesToTry) {
            val min = AudioRecord.getMinBufferSize(rate, channelConfig, audioFormat)
            if (min <= 0) {
                log("采样率不可用: ${rate}Hz (minBufferSize=$min)")
                continue
            }
            val bufSize = min // use minimal stable buffer to reduce per-event payload
            for (src in sourcesToTry) {
                var rec: AudioRecord? = null
                try {
                    rec = AudioRecord(src, rate, channelConfig, audioFormat, bufSize)
                } catch (_: Exception) { rec = null }
                if (rec == null || rec.state != AudioRecord.STATE_INITIALIZED) {
                    try { rec?.release() } catch (_: Exception) {}
                    log("初始化失败: ${sourceName(src)} @ ${rate}Hz")
                    continue
                }
                // 启动并尝试读取
                try {
                    rec.startRecording()
                } catch (_: Exception) {
                    try { rec.release() } catch (_: Exception) {}
                    log("startRecording 失败: ${sourceName(src)} @ ${rate}Hz")
                    continue
                }
                val probeBuf = ByteArray(bufSize)
                var nonZero = false
                var totalRead = 0
                // 连续读取最多 5 次（约百毫秒），若出现任何非零样本即认为可用
                for (i in 0 until 5) {
                    val n = try { rec.read(probeBuf, 0, probeBuf.size) } catch (_: Exception) { -1 }
                    if (n > 0) {
                        totalRead += n
                        for (k in 0 until n) {
                            if (probeBuf[k].toInt() != 0) { nonZero = true; break }
                        }
                        if (nonZero) break
                        try { Thread.sleep(15) } catch (_: InterruptedException) {}
                    } else if (n == AudioRecord.ERROR_INVALID_OPERATION) {
                        log("读取错误(ERROR_INVALID_OPERATION): ${sourceName(src)} @ ${rate}Hz")
                        break
                    } else {
                        try { Thread.sleep(10) } catch (_: InterruptedException) {}
                    }
                }
                if (nonZero) {
                    // 命中可用配置
                    recorder = rec
                    sampleRate = rate
                    recorderBufferSize = bufSize
                    log("录音可用: ${sourceName(src)} @ ${rate}Hz, buf=$bufSize, 探测读取=$totalRead 字节")
                    return true
                } else {
                    // 未检测到有效音频，释放并试下一个源
                    try { rec.stop() } catch (_: Exception) {}
                    try { rec.release() } catch (_: Exception) {}
                    log("无有效音频(全零?): ${sourceName(src)} @ ${rate}Hz, 改试下一个")
                }
            }
        }
        return false
    }

    private fun startRecordingInternal(): Boolean {
    val r = recorder ?: return false
        if (isRecording) return true
        try {
            // 进入通话模式，部分设备下 VOICE_* 源需要此模式才能产出数据
            val ctx = applicationContext
            if (ctx != null) {
                val am = ctx.getSystemService(Context.AUDIO_SERVICE) as AudioManager
                previousAudioMode = am.mode
                try { am.mode = AudioManager.MODE_IN_COMMUNICATION } catch (_: Exception) {}
            }
            r.startRecording()
        } catch (_: Exception) {
            return false
        }
        isRecording = true
        // 开启内建回声消除/自动增益/降噪（若设备支持）
        try {
            val session = r.audioSessionId
            if (Build.VERSION.SDK_INT >= 16) {
                try { if (AcousticEchoCanceler.isAvailable()) AcousticEchoCanceler.create(session)?.enabled = true } catch (_: Exception) {}
                try { if (AutomaticGainControl.isAvailable()) AutomaticGainControl.create(session)?.enabled = true } catch (_: Exception) {}
                try { if (NoiseSuppressor.isAvailable()) NoiseSuppressor.create(session)?.enabled = true } catch (_: Exception) {}
            }
        } catch (_: Exception) {}

        recordingThread = Thread {
        // 将录音线程优先级提高到音频优先级，降低丢帧概率
        try { android.os.Process.setThreadPriority(android.os.Process.THREAD_PRIORITY_AUDIO) } catch (_: Exception) {}
            val buf = ByteArray(recorderBufferSize)
            var bytesSinceLog = 0
            var lastLog = System.currentTimeMillis()
            var lastUiEmit = 0L
            while (isRecording) {
                try {
                    val n = r.read(buf, 0, buf.size)
            if (n > 0) {
                        // 本地直通：直接写入播放器，减少 Dart 往返调用降低卡顿
                        if (nativeLoopback) {
                            // 统一走写入队列，由写线程完成投喂，提升稳定性
                            synchronized(writeQueue) {
                                while (queuedBytes + n > MAX_QUEUE_BYTES && !writeQueue.isEmpty()) {
                                    val old = writeQueue.removeFirst(); queuedBytes -= old.size
                                }
                                writeQueue.addLast(buf.copyOf(n)); queuedBytes += n
                            }
                        }
                        // 向上层发送数据用于可视化/录音（节流，避免主线程过载）
                        val now = System.currentTimeMillis()
                        if (uiEmitIntervalMs == 0 || now - lastUiEmit >= uiEmitIntervalMs) {
                            // If not recording and using native loopback, only emit a small slice for visualization.
                            val emitLen = if (!recordingToFile && nativeLoopback) kotlin.math.min(n, maxEmitBytes) else n
                            sendData(buf.copyOf(emitLen))
                            lastUiEmit = now
                        }
                        bytesSinceLog += n
                        if (logging && now - lastLog >= 1000) {
                            log("录音速率: ${bytesSinceLog} 字节/秒 (约 ${(bytesSinceLog / 2)} 帧 @${sampleRate}Hz)")
                            bytesSinceLog = 0
                            lastLog = now
                        }
                    } else if (n == AudioRecord.ERROR_INVALID_OPERATION) {
                        if (logging) log("读取返回 ERROR_INVALID_OPERATION，准备退出录音循环")
                        break
                    } else if (n == AudioRecord.ERROR_BAD_VALUE) {
                        if (logging) log("读取返回 ERROR_BAD_VALUE，继续尝试")
                    } else {
                        if (logging) log("读取返回 $n，继续尝试")
                    }
                } catch (_: Exception) {
                    if (logging) log("读取异常，准备退出录音循环")
                    break
                }
            }
            if (logging) log("录音循环已结束")
        }
        recordingThread?.priority = Thread.NORM_PRIORITY + 1
        recordingThread?.start()
        // 录音开始也计入通话模式引用计数，便于与播放对称
        enterCommMode()
        return true
    }

    private fun stopRecordingInternal() {
        isRecording = false
        try {
            recordingThread?.join(200)
        } catch (_: InterruptedException) {}
        recordingThread = null
        try {
            recorder?.stop()
        } catch (_: Exception) {}
        try {
            recorder?.release()
        } catch (_: Exception) {}
    // 离开通话模式（与 startRecordingInternal 对称）
    leaveCommMode()
        recorder = null
    }

    private fun initPlayer(): Boolean {
        val channelConfig = AudioFormat.CHANNEL_OUT_MONO
        val audioFormat = AudioFormat.ENCODING_PCM_16BIT
    var min = AudioTrack.getMinBufferSize(sampleRate, channelConfig, audioFormat)
        if (min <= 0) min = (sampleRate / 5)
    // 加大播放缓冲，抵抗 Dart/调度抖动，降低破音/卡顿
    playerBufferSize = min * 4

        player = try {
            if (Build.VERSION.SDK_INT >= 26) {
                val builder = AudioTrack.Builder()
                    .setAudioAttributes(
                        AudioAttributes.Builder()
                            .setUsage(
                                if (playerUsageMedia) AudioAttributes.USAGE_MEDIA
                                else AudioAttributes.USAGE_VOICE_COMMUNICATION
                            )
                            .setContentType(
                                if (playerUsageMedia) AudioAttributes.CONTENT_TYPE_MUSIC
                                else AudioAttributes.CONTENT_TYPE_SPEECH
                            )
                            .build()
                    )
                    .setAudioFormat(
                        AudioFormat.Builder()
                            .setEncoding(audioFormat)
                            .setSampleRate(sampleRate)
                            .setChannelMask(channelConfig)
                            .build()
                    )
                    .setTransferMode(AudioTrack.MODE_STREAM)
                    .setBufferSizeInBytes(playerBufferSize)
                // 尝试开启低时延性能模式（Android 10+ 部分设备支持）
                try {
                    val method = builder.javaClass.getMethod("setPerformanceMode", Int::class.javaPrimitiveType)
                    val low = AudioTrack::class.java.getField("PERFORMANCE_MODE_LOW_LATENCY").getInt(null)
                    method.invoke(builder, low)
                } catch (_: Exception) {}
                builder.build()
            } else {
                @Suppress("DEPRECATION")
                AudioTrack(
                    if (playerUsageMedia) AudioManager.STREAM_MUSIC else AudioManager.STREAM_VOICE_CALL,
                    sampleRate,
                    channelConfig,
                    audioFormat,
                    playerBufferSize,
                    AudioTrack.MODE_STREAM
                )
            }
        } catch (_: Exception) { null }
    val ok = player?.state == AudioTrack.STATE_INITIALIZED
    if (ok) configureEffectsInternal()
    return ok
    }

    private fun startPlayerInternal(): Boolean {
        val p = player ?: return false
        requestFocus()
    // 仅在通话用途时进入通话模式；媒体播放走系统媒体路径，避免处理链干扰
    if (!playerUsageMedia) enterCommMode()
        return try {
            p.play()
            try {
                if (Build.VERSION.SDK_INT >= 21) {
                    p.setVolume(1.0f)
                } else {
                    @Suppress("DEPRECATION")
                    p.setStereoVolume(1.0f, 1.0f)
                }
            } catch (_: Exception) {}
            startWriterThread()
            true
        } catch (_: Exception) { false }
    }

    private fun requestFocus() {
        val ctx = applicationContext ?: return
        val am = ctx.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        try {
            if (Build.VERSION.SDK_INT >= 26) {
                val attrs = AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_MEDIA)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                    .build()
                val req = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
                    .setAudioAttributes(attrs)
                    .setOnAudioFocusChangeListener { }
                    .build()
                val res = am.requestAudioFocus(req)
                log("audioFocus result=$res")
            } else {
                @Suppress("DEPRECATION")
                val res = am.requestAudioFocus(null, AudioManager.STREAM_MUSIC, AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
                log("audioFocus(legacy) result=$res")
            }
        } catch (_: Exception) {
        }
    }

    private fun applyPreferredDevice() {
        if (Build.VERSION.SDK_INT < 23) return
        val p = player ?: return
        val ctx = applicationContext ?: return
        try {
            val am = ctx.getSystemService(Context.AUDIO_SERVICE) as AudioManager
            val outs = am.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
            val targetType = if (preferSpeaker) AudioDeviceInfo.TYPE_BUILTIN_SPEAKER else 0
            var device: AudioDeviceInfo? = null
            if (preferSpeaker) {
                for (d in outs) {
                    if (d.type == targetType) { device = d; break }
                }
            }
            val ok = p.setPreferredDevice(device)
            log("setPreferredDevice speaker=$preferSpeaker -> $ok")
        } catch (_: Exception) {}
    }

    private fun stopPlayerInternal() {
        try { player?.pause() } catch (_: Exception) {}
        try { player?.flush() } catch (_: Exception) {}
        try { player?.release() } catch (_: Exception) {}
        player = null
    // 停止写入线程并清空队列
    stopWriterThread()
    synchronized(writeQueue) { writeQueue.clear(); queuedBytes = 0 }
    // 释放音效实例
    try { loudness?.release() } catch (_: Exception) {}
    try { bassBoost?.release() } catch (_: Exception) {}
    loudness = null
    bassBoost = null
    // 离开通话模式（仅在通话用途中进入过）
    if (!playerUsageMedia) leaveCommMode()
    }

    private fun startWriterThread() {
        if (writing) return
        writing = true
        writeThread = Thread {
            try { android.os.Process.setThreadPriority(android.os.Process.THREAD_PRIORITY_AUDIO) } catch (_: Exception) {}
            while (writing) {
                val p = player
                if (p == null) {
                    try { Thread.sleep(5) } catch (_: InterruptedException) {}
                    continue
                }
                var chunk: ByteArray? = null
                synchronized(writeQueue) {
                    if (!writeQueue.isEmpty()) {
                        chunk = writeQueue.removeFirst()
                        queuedBytes -= chunk!!.size
                        if (queuedBytes < 0) queuedBytes = 0
                    }
                }
                if (chunk == null) {
                    try { Thread.sleep(2) } catch (_: InterruptedException) {}
                    continue
                }
                var off = 0
                val len = chunk!!.size
                while (off < len && writing) {
                    val state = try { p.playState } catch (_: Exception) { 0 }
                    if (state != AudioTrack.PLAYSTATE_PLAYING) {
                        // 若暂停/seek，丢弃剩余片段，等待恢复
                        off = len
                        break
                    }
                    // 录音直通倾向非阻塞(低延迟)；录音文件回放倾向阻塞(更稳)
                    val mode = if (nativeLoopback) AudioTrack.WRITE_NON_BLOCKING else AudioTrack.WRITE_BLOCKING
                    val wrote = try { p.write(chunk!!, off, len - off, mode) } catch (_: Exception) { -1 }
                    if (wrote > 0) {
                        off += wrote
                    } else {
                        try { Thread.sleep(2) } catch (_: InterruptedException) {}
                    }
                }
            }
        }.also { it.priority = Thread.NORM_PRIORITY + 1 }
        writeThread?.start()
    }

    private fun stopWriterThread() {
        writing = false
        try { writeThread?.join(200) } catch (_: InterruptedException) {}
        writeThread = null
    }

    private fun routeToSpeaker(useSpeaker: Boolean) {
        val ctx = applicationContext ?: return
        val am = ctx.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        try {
            // Android 12L/13+：优先使用通信设备路由，能更精确地绕开蓝牙
            if (Build.VERSION.SDK_INT >= 31) {
                val devices = am.availableCommunicationDevices
                if (useSpeaker) {
                    val spk = devices.firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER }
                    if (spk != null) am.setCommunicationDevice(spk)
                } else {
                    // 释放为系统默认（可能走蓝牙）
                    am.clearCommunicationDevice()
                }
            }
            // 同时设置传统开关，提高兼容性
            am.isSpeakerphoneOn = useSpeaker
            if (useSpeaker) {
                // 关闭蓝牙 SCO，避免仍走耳机/音箱（语音通话场景下常见）
                try { am.stopBluetoothSco() } catch (_: Exception) {}
                try { am.isBluetoothScoOn = false } catch (_: Exception) {}
            }
        } catch (_: Exception) {
        }
    }

    private fun sendStatus(name: String, status: String) {
        val map: MutableMap<String, Any> = HashMap()
        map["name"] = name
        map["data"] = status
    postEvent(name, status)
    }

    private fun sendData(data: ByteArray) {
        // 保证在主线程发送，符合平台通道约定，避免丢事件
        mainHandler.post {
            val map: MutableMap<String, Any> = HashMap()
            map["name"] = "dataPeriod"
            map["data"] = data
            try { eventSink?.success(map) } catch (_: Exception) {}
        }
    }

    private fun enterCommMode() {
        val ctx = applicationContext ?: return
        val am = ctx.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        try {
            if (commModeUsers == 0) previousAudioMode = am.mode
            commModeUsers++
            am.mode = AudioManager.MODE_IN_COMMUNICATION
            if (logging) log("进入通话模式，引用计数=$commModeUsers (prev=$previousAudioMode)")
        } catch (_: Exception) {}
    }

    private fun leaveCommMode() {
        val ctx = applicationContext ?: return
        val am = ctx.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        try {
            if (commModeUsers > 0) commModeUsers--
            if (commModeUsers == 0) {
                am.mode = previousAudioMode
                if (logging) log("恢复音频模式为 $previousAudioMode")
            } else {
                if (logging) log("通话模式仍被占用，引用计数=$commModeUsers")
            }
        } catch (_: Exception) {}
    }
    // ActivityAware (no-op but required for routing on some devices)
    override fun onAttachedToActivity(binding: ActivityPluginBinding) {}
    override fun onDetachedFromActivityForConfigChanges() {}
    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {}
    override fun onDetachedFromActivity() {}
}
