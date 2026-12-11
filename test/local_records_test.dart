import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gamdo/core/services/database.dart';
import 'package:gamdo/core/services/local_records_service.dart';
import 'package:gamdo/core/services/session_service.dart';
import 'package:gamdo/core/services/storage_service.dart';
import 'package:gamdo/features/auth/data/repositories/auth_repository_impl.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

/// 모든 요청에 같은 응답을 주는 가짜 어댑터. 받은 요청을 기록한다.
class _FakeAdapter implements HttpClientAdapter {
  _FakeAdapter(this.handler);

  final FutureOr<(int, Object?)> Function(RequestOptions options) handler;
  final requests = <RequestOptions>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    final (status, body) = await handler(options);
    return ResponseBody.fromString(
      jsonEncode(body),
      status,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

const _v3Ddl = 'CREATE TABLE "analysis_records" ('
    '"id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, '
    '"image_path" TEXT NOT NULL, '
    '"thumbnail_path" TEXT NULL, '
    '"analysis_json" TEXT NOT NULL, '
    '"style_category" TEXT NOT NULL, '
    '"color_temperature" TEXT NOT NULL, '
    '"transform_json" TEXT NULL, '
    '"created_at" INTEGER NOT NULL DEFAULT (CAST(strftime(\'%s\', CURRENT_TIMESTAMP) AS INTEGER)))';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory docs;
  late AppDatabase db;
  late LocalRecordsService service;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    SessionService.resetForTesting();
    docs = await Directory.systemTemp.createTemp('gamdo_local_records_');
    db = AppDatabase.forTesting(NativeDatabase.memory());
    service = LocalRecordsService(
      database: db,
      documentsDir: () async => docs.path,
    );
  });

  tearDown(() async {
    await db.close();
    if (await docs.exists()) await docs.delete(recursive: true);
  });

  /// 원본·썸네일 파일을 만들고 그 기록을 넣는다. (id, 원본, 썸네일) 반환.
  Future<(int, File, File)> addRecord(String name, {String? owner}) async {
    final image = File(p.join(docs.path, 'photos', '$name.jpg'));
    final thumb = File(p.join(docs.path, 'photos', 'after_$name.jpg'));
    await image.create(recursive: true);
    await thumb.create(recursive: true);
    final id = await db.insertAnalysis(AnalysisRecordsCompanion.insert(
      imagePath: p.join('photos', '$name.jpg'),
      thumbnailPath: Value(p.join('photos', 'after_$name.jpg')),
      analysisJson: '{}',
      styleCategory: 's',
      colorTemperature: 'c',
      ownerId: Value(owner),
    ));
    return (id, image, thumb);
  }

  Future<List<String?>> owners() async =>
      [for (final r in await db.getAllAnalyses()) r.ownerId];

  group('DB 마이그레이션', () {
    test('v3 → v4: 기존 행이 살아 있고 ownerId는 null, 새 컬럼에 쓸 수 있다', () async {
      final old = AppDatabase.forTesting(NativeDatabase.memory(setup: (raw) {
        raw.execute(_v3Ddl);
        raw.execute(
          'INSERT INTO analysis_records (image_path, thumbnail_path, '
          'analysis_json, style_category, color_temperature, transform_json, '
          'created_at) '
          "VALUES ('photos/a.jpg', 'photos/after_a.jpg', '{\"x\":1}', "
          "'필름', 'warm', '{\"version\":1}', 1700000000)",
        );
        raw.execute('PRAGMA user_version = 3');
      }));
      addTearDown(old.close);

      final rows = await old.getAllAnalyses();
      expect(rows, hasLength(1));
      expect(rows.single.imagePath, 'photos/a.jpg');
      expect(rows.single.transformJson, '{"version":1}');
      expect(rows.single.ownerId, isNull);

      expect(await old.claimUnownedAnalyses('111'), 1);
      expect((await old.getAllAnalyses()).single.ownerId, '111');
    });
  });

  group('LocalRecordsService', () {
    test('deleteAll: 모든 기록과 사진 파일, 기록이 가리키지 않는 파일까지 지운다',
        () async {
      final (_, image1, thumb1) = await addRecord('a', owner: '111');
      final (_, image2, thumb2) = await addRecord('b');
      // 취소·실패로 남은 파일 (어느 기록도 가리키지 않는다)
      final orphan = File(p.join(docs.path, 'photos', 'orphan.jpg'));
      await orphan.create();
      // 사진 폴더 밖의 파일은 건드리지 않는다
      final other = File(p.join(docs.path, 'gamdo.db'));
      await other.create();

      expect(await service.deleteAll(), 2);

      expect(await db.getAllAnalyses(), isEmpty);
      for (final f in [image1, thumb1, image2, thumb2, orphan]) {
        expect(await f.exists(), isFalse, reason: f.path);
      }
      expect(await other.exists(), isTrue);
    });

    test('deleteAll: 기록이 없어도, 사진 폴더가 없어도 조용히 끝난다', () async {
      expect(await service.deleteAll(), 0);
    });

    test('deleteAll: 파일이 이미 없어진 기록도 지운다', () async {
      final (_, image, thumb) = await addRecord('a', owner: '111');
      await image.delete();
      await thumb.delete();
      expect(await service.deleteAll(), 1);
      expect(await db.getAllAnalyses(), isEmpty);
    });

    test('deleteAll: 예전 방식(절대 경로)으로 저장된 기록의 파일도 지운다', () async {
      final image = File(p.join(docs.path, 'photos', 'legacy.jpg'));
      await image.create(recursive: true);
      await db.insertAnalysis(AnalysisRecordsCompanion.insert(
        imagePath: image.path,
        analysisJson: '{}',
        styleCategory: 's',
        colorTemperature: 'c',
      ));
      expect(await service.deleteAll(), 1);
      expect(await image.exists(), isFalse);
    });

    test('deleteOwnedByOthers: 다른 계정 것만 지운다 (내 것·주인 없는 것은 남김)',
        () async {
      final (_, mineImage, _) = await addRecord('mine', owner: '111');
      final (_, otherImage, otherThumb) = await addRecord('other', owner: '222');
      final (_, guestImage, _) = await addRecord('guest');

      expect(await service.deleteOwnedByOthers('111'), 1);

      expect(await owners(), unorderedEquals(<String?>['111', null]));
      expect(await mineImage.exists(), isTrue);
      expect(await guestImage.exists(), isTrue);
      expect(await otherImage.exists(), isFalse);
      expect(await otherThumb.exists(), isFalse);
    });

    test('claimUnowned: 주인 없는 기록만 넘겨받는다', () async {
      await addRecord('guest1');
      await addRecord('guest2');
      await addRecord('other', owner: '222');

      expect(await service.claimUnowned('111'), 2);
      expect(await owners(), unorderedEquals(<String?>['111', '111', '222']));
      // 다시 불러도 바뀌는 것이 없다
      expect(await service.claimUnowned('111'), 0);
    });

    test('빈 계정 ID로는 아무것도 하지 않는다', () async {
      await addRecord('guest');
      await addRecord('other', owner: '222');
      expect(await service.claimUnowned(''), 0);
      expect(await service.deleteOwnedByOthers(''), 0);
      expect(await owners(), unorderedEquals(<String?>[null, '222']));
    });
  });

  group('AuthRepositoryImpl × 기기 기록', () {
    late StorageService storage;

    setUp(() {
      storage = StorageService();
    });

    AuthRepositoryImpl repo(_FakeAdapter adapter) => AuthRepositoryImpl(
          dio: Dio()..httpClientAdapter = adapter,
          storage: storage,
          session: SessionService(
              storage: storage, dio: Dio()..httpClientAdapter = adapter),
          localRecords: service,
        );

    test('연결 해제: 서버 삭제를 요청하고 기기의 기록·사진·로그인 정보를 모두 지운다',
        () async {
      await storage.setInstagramToken('ig');
      await storage.setInstagramUserId('111');
      await storage.setSession(token: 'sess', expiresAt: 2000000000);
      final (_, image, thumb) = await addRecord('a', owner: '111');
      await addRecord('b');
      final adapter = _FakeAdapter((_) => (200, {'success': true}));

      await repo(adapter).logout();

      expect(adapter.requests.single.method, 'DELETE');
      expect(adapter.requests.single.uri.path, '/api/me/data');
      expect(await db.getAllAnalyses(), isEmpty);
      expect(await image.exists(), isFalse);
      expect(await thumb.exists(), isFalse);
      expect(await storage.getInstagramToken(), isNull);
      expect(await storage.getSessionToken(), isNull);
    });

    test('연결 해제: 서버가 응답하지 않아도 기기의 기록은 지운다', () async {
      await storage.setInstagramToken('ig');
      await storage.setInstagramUserId('111');
      final (_, image, _) = await addRecord('a', owner: '111');
      final adapter = _FakeAdapter((_) => (500, {'detail': 'boom'}));

      await repo(adapter).logout();

      expect(await db.getAllAnalyses(), isEmpty);
      expect(await image.exists(), isFalse);
      expect(await storage.getInstagramToken(), isNull);
    });

    test('앱 시작(연결 상태 복원): 주인 없는 예전 기록을 지금 계정 것으로 돌린다',
        () async {
      await storage.setInstagramToken('ig');
      await storage.setInstagramUserId('111');
      await addRecord('legacy');
      final adapter = _FakeAdapter((_) => (200, {'success': true}));

      final restored = await repo(adapter).restoreSession();

      expect(restored.isConnected, isTrue);
      expect(await owners(), ['111']);
      expect(adapter.requests, isEmpty);
    });

    test('앱 시작(미연결): 기록을 건드리지 않는다', () async {
      final (_, image, _) = await addRecord('guest');
      await addRecord('previous', owner: '111');
      final adapter = _FakeAdapter((_) => (200, {'success': true}));

      final restored = await repo(adapter).restoreSession();

      expect(restored.isConnected, isFalse);
      expect(await owners(), unorderedEquals(<String?>[null, '111']));
      expect(await image.exists(), isTrue);
    });
  });
}
