<!-- Use this file to provide workspace-specific custom instructions to Copilot. For more details, visit https://code.visualstudio.com/docs/copilot/copilot-customization#_use-a-githubcopilotinstructionsmd-file -->

Project: Flutter Android app "手机麦克风"
- Use Material 3 (ThemeData.useMaterial3 = true)
- Implement mic loopback with `sound_stream` (RecorderStream -> PlayerStream)
- Keep latency minimal; prefer 48k sample rate
- Settings: sampleRate (16k/44.1k/48k), bufferSize hint (128/256/512/1024), channels (1/2 though plugin is mono), output route toggle (usePhoneSpeaker vs system route)
- Persist settings via SharedPreferences
- Request and handle microphone permission using `permission_handler`
- Android: Require RECORD_AUDIO, app label is 手机麦克风
