import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mockito/mockito.dart';
import 'package:nightmail/core/platform/sub_window_session.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

class _FakePathProviderPlatform extends Mock
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _FakePathProviderPlatform(this.path);
  final String path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}

/// The Calendar, Tasks, Chat and Commitments windows open at quit are opened
/// again at the next launch — and nothing else is.
void main() {
  late Directory tempDir;
  late List<String> opened;

  SubWindowSession session(List<String?> open) => SubWindowSession(
        openTypes: () async => [for (final t in open) ?t],
        open: (type) async => opened.add(type),
      );

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('sub_window_session_test');
    PathProviderPlatform.instance = _FakePathProviderPlatform(tempDir.path);
    SubWindowSession.resetForTest();
    opened = [];
  });

  tearDown(() => tempDir.deleteSync(recursive: true));

  test('reopens the one-of-a-kind windows open at quit, in a fixed order',
      () async {
    await session(['chat', 'compose', 'emailView', 'calendar', 'commitments'])
        .record();
    await session(const []).reopen();
    expect(opened, ['calendar', 'chat', 'commitments']);
  });

  test('none open at quit reopens none', () async {
    await session(['calendar']).record();
    await session(const []).record();
    await session(const []).reopen();
    expect(opened, isEmpty);
  });

  test('reopens once per process', () async {
    await session(['tasks']).record();
    await session(const []).reopen();
    await session(const []).reopen();
    expect(opened, ['tasks']);
  });

  test('a first launch, with nothing recorded, opens nothing', () async {
    await session(const []).reopen();
    expect(opened, isEmpty);
  });

  test('a window that fails to open does not stop the rest', () async {
    await session(['calendar', 'tasks']).record();
    await SubWindowSession(
      openTypes: () async => const [],
      open: (type) async {
        if (type == 'calendar') throw StateError('no engine');
        opened.add(type);
      },
    ).reopen();
    expect(opened, ['tasks']);
  });
}
