import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:znaika/app_globals.dart';
import 'package:znaika/live_transcriber.dart';
import 'package:znaika/meetings.dart';
import 'package:znaika/transcriber.dart';

class FakeMeetingStore extends Fake implements MeetingStore {
  int meetings = 0;
  FileSystemException? writeError;
  @override
  void setNoteTemplate(Directory dir, String? id) {
    if (writeError case final error?) throw error;
  }

  Completer<void>? saving;

  @override
  Future<void> finish(Directory dir, {required String title, double? durationSeconds}) async {}

  @override
  Future<void> setProcessing(
    Directory dir,
    bool processing, {
    Map<String, String>? binding,
    ProcessingOperation operation = ProcessingOperation.summarize,
  }) async {
    await saving?.future;
  }

  late Directory created;
  @override
  Future<Directory> create(DateTime startedAt) async {
    meetings++;
    created = appSupportDir.createTempSync('attempt');
    return created;
  }
}

class FakeLiveTranscriber extends Fake implements LiveTranscriber {
  bool cancelled = false;
  @override
  void pause() {}
  final loaded = Completer<void>();
  final speech = StreamController<Utterance>.broadcast();
  final drafts = StreamController<PartialUtterance>.broadcast();

  @override
  Future<void> get ready => loaded.future;
  @override
  Stream<Utterance> get utterances => speech.stream;
  @override
  Stream<PartialUtterance> get partials => drafts.stream;
  @override
  void cancel() {
    cancelled = true;
    speech.close();
    drafts.close();
  }
}

void mockCapture(TestDefaultBinaryMessenger messenger, {Map<String, Future<Object?>> replies = const {}}) {
  for (final name in ['meet_capture/audio', 'meet_capture/levels']) {
    messenger.setMockMethodCallHandler(MethodChannel(name), (_) async => null);
  }
  messenger.setMockMethodCallHandler(const MethodChannel('meet_capture'), (call) async {
    if (call.method == 'start') File('${(call.arguments as Map)['outDir']}/mic.wav').createSync();
    if (replies[call.method] case final answer?) return answer;
    return switch (call.method) {
      'start' => {'micDevice': 'Микрофон'},
      'pause' || 'resume' => true,
      'stop' => {'files': [], 'tail': {}},
      _ => throw UnsupportedError(call.method),
    };
  });
}

// завершение подписок на системные каналы проходит через очередь вне тестовых часов
Future<void> flushChannels(WidgetTester tester) async {
  for (var i = 0; i < 3; i++) {
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
  }
  await tester.pump();
}
