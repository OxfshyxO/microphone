library sound_stream;

import 'dart:async';
import 'dart:typed_data';
import 'package:flutter/services.dart';

part 'recorder_stream.dart';
part 'player_stream.dart';

late final MethodChannel _methodChannel;
final _eventsStreamController = StreamController<dynamic>.broadcast();
late final EventChannel _eventChannel;

enum SoundStreamStatus { Unset, Initialized, Playing, Stopped }

class SoundStream {
  static final SoundStream _instance = SoundStream._internal();
  factory SoundStream() => _instance;
  SoundStream._internal() {
    _methodChannel = const MethodChannel('vn.casperpas.sound_stream:methods');
    _eventChannel = const EventChannel('vn.casperpas.sound_stream:events');
    _eventChannel.receiveBroadcastStream().listen((event) {
      _eventsStreamController.add(event);
    });
  }

  RecorderStream get recorder => RecorderStream();
  PlayerStream get player => PlayerStream();

  Stream<dynamic> get logs => _eventsStreamController.stream.where((e) => e is Map && e['name'] == 'log');
}

String _enumToString(Object o) => o.toString().split('.').last;
