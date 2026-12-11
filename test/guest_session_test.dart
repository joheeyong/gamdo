import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gamdo/core/constants/api_constants.dart';
import 'package:gamdo/core/network/api_client.dart';
import 'package:gamdo/core/network/api_exception.dart';
import 'package:gamdo/core/services/session_service.dart';
import 'package:gamdo/core/services/storage_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 경로별로 미리 정한 응답을 돌려주는 가짜 어댑터. 받은 요청을 기록한다.
class _FakeAdapter implements HttpClientAdapter {
  _FakeAdapter(this.handler);

  final FutureOr<(int, Object?)> Function(RequestOptions options) handler;
  final requests = <RequestOptions>[];

  List<String> get paths => [for (final r in requests) r.uri.path];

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

Dio _dioWith(_FakeAdapter adapter) => Dio()..httpClientAdapter = adapter;

const _agent = ApiConstants.defaultProxyUrl;
const _guestPath = SessionService.guestSessionPath;

(int, Object?) _guestSession(String token) => (
      200,
      {
        'success': true,
        'data': {
          'session_token': token,
          'session_expires_at': 2000000000,
          'user_id': 'guest:abc',
          'guest': true,
        },
      },
    );

void main() {
  late StorageService storage;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    storage = StorageService();
    SessionService.resetForTesting();
  });

  Dio agentDio(_FakeAdapter adapter) => _dioWith(adapter)
    ..interceptors.add(AuthInterceptor(
      storage: storage,
      sessionService: SessionService(storage: storage, dio: _dioWith(adapter)),
      retryDio: _dioWith(adapter),
    ));

  group('게스트 세션 (Instagram 미연결)', () {
    test('세션이 없으면 요청 전에 게스트 세션을 받아 붙인다', () async {
      final adapter = _FakeAdapter((o) => o.uri.path == _guestPath
          ? _guestSession('guest-1')
          : (200, {'success': true}));
      final dio = agentDio(adapter);

      await dio.post('$_agent/api/jobs/analyze-and-transform', data: {'a': 1});

      // 사진을 올리기 전에 세션부터 받는다 — 401을 받고 다시 올리지 않는다.
      expect(adapter.paths, [_guestPath, '/api/jobs/analyze-and-transform']);
      expect(adapter.requests.last.headers['Authorization'], 'Bearer guest-1');
      expect(await storage.getSessionToken(), 'guest-1');
    });

    test('받은 게스트 세션은 다음 요청에도 그대로 쓴다', () async {
      final adapter = _FakeAdapter((o) => o.uri.path == _guestPath
          ? _guestSession('guest-1')
          : (200, {'success': true}));
      final dio = agentDio(adapter);

      await dio.get('$_agent/api/jobs/1');
      await dio.get('$_agent/api/jobs/1');
      await dio.post('$_agent/api/apply-transform', data: {});

      expect(adapter.paths.where((p) => p == _guestPath), hasLength(1));
    });

    test('게스트 세션 요청에는 Instagram 토큰도 user_id도 싣지 않는다', () async {
      final adapter = _FakeAdapter((o) => o.uri.path == _guestPath
          ? _guestSession('guest-1')
          : (200, {'success': true}));
      await agentDio(adapter).get('$_agent/api/jobs/1');

      final guestRequest =
          adapter.requests.firstWhere((r) => r.uri.path == _guestPath);
      expect(guestRequest.data, isEmpty);
      expect(guestRequest.headers['Authorization'], isNull);
    });

    test('게스트 세션이 만료돼 401이면 새로 받아 원요청을 1회 재시도한다', () async {
      await storage.setSession(token: 'expired', expiresAt: 1);
      final adapter = _FakeAdapter((o) {
        if (o.uri.path == _guestPath) return _guestSession('guest-2');
        if (o.headers['Authorization'] == 'Bearer guest-2') {
          return (200, {'success': true, 'data': 'ok'});
        }
        return (401, {'success': false, 'error_code': 'session_invalid'});
      });

      final res = await agentDio(adapter).post('$_agent/api/apply-transform');

      expect(res.data['data'], 'ok');
      expect(adapter.paths,
          ['/api/apply-transform', _guestPath, '/api/apply-transform']);
    });

    test('세션을 받지 못하면 30초 동안은 요청마다 다시 시도하지 않는다', () async {
      final adapter = _FakeAdapter((o) => o.uri.path == _guestPath
          ? (404, {'detail': 'Not Found'})
          : (200, {'success': true}));
      final dio = agentDio(adapter);

      await dio.get('$_agent/api/jobs/1');
      await dio.get('$_agent/api/jobs/1');
      await dio.get('$_agent/api/jobs/1');

      expect(adapter.paths.where((p) => p == _guestPath), hasLength(1));
      // 세션 없이도 요청 자체는 나간다 (인증을 강제하지 않는 서버에서는 통과)
      expect(adapter.paths.where((p) => p == '/api/jobs/1'), hasLength(3));
    });

    test('쉬는 시간이 지나면 다시 시도한다', () async {
      var available = false;
      final adapter = _FakeAdapter((o) => available
          ? _guestSession('guest-1')
          : (503, {'success': false, 'error_code': 'session_not_configured'}));
      final service = SessionService(storage: storage, dio: _dioWith(adapter));
      final t0 = DateTime(2026, 12, 11, 10);

      expect(await service.ensureSession(now: t0), isFalse);
      available = true;
      expect(
          await service.ensureSession(
              now: t0.add(const Duration(seconds: 29))),
          isFalse);
      expect(adapter.requests, hasLength(1));
      expect(
          await service.ensureSession(
              now: t0.add(const Duration(seconds: 31))),
          isTrue);
      expect(adapter.requests, hasLength(2));
    });

    test('세션을 못 받은 요청이 401을 받아도 발급을 또 시도하지 않는다', () async {
      final adapter = _FakeAdapter((o) => o.uri.path == _guestPath
          ? (429, {'success': false, 'error_code': 'rate_limited'})
          : (401, {'success': false, 'error_code': 'session_invalid'}));

      await expectLater(
        agentDio(adapter).get('$_agent/api/jobs/1'),
        throwsA(isA<DioException>()
            .having((e) => e.response?.statusCode, 'status', 401)),
      );
      expect(adapter.paths, [_guestPath, '/api/jobs/1']);
    });

    test('응답을 기다리는 사이 로그인이 끝났으면 사용자 세션을 덮어쓰지 않는다',
        () async {
      final gate = Completer<void>();
      final adapter = _FakeAdapter((o) async {
        await gate.future;
        return _guestSession('guest-late');
      });
      final service = SessionService(storage: storage, dio: _dioWith(adapter));

      final pending = service.refreshSession();
      await Future<void>.delayed(Duration.zero);
      // 로그인 완료: Instagram 토큰과 사용자 세션이 저장된다
      await storage.setInstagramToken('ig');
      await storage.setSession(token: 'user-session', expiresAt: 2000000000);
      gate.complete();

      expect(await pending, SessionRefreshResult.unavailable);
      expect(await storage.getSessionToken(), 'user-session');
    });

    test('Instagram을 연결했으면 게스트가 아니라 사용자 세션을 받는다', () async {
      await storage.setInstagramToken('ig');
      await storage.setInstagramUserId('123');
      final adapter = _FakeAdapter((o) => o.uri.path ==
              SessionService.sessionPath
          ? (
              200,
              {
                'success': true,
                'data': {
                  'session_token': 'user-1',
                  'session_expires_at': 2000000000,
                  'user_id': '123',
                },
              },
            )
          : (200, {'success': true}));

      await agentDio(adapter).get('$_agent/api/reference-images/123');

      expect(adapter.paths,
          [SessionService.sessionPath, '/api/reference-images/123']);
      expect(adapter.requests.last.headers['Authorization'], 'Bearer user-1');
    });

    test('연결을 해제하면 사용자 세션이 지워지고 다음 요청은 게스트 세션으로 간다',
        () async {
      await storage.setInstagramToken('ig');
      await storage.setSession(token: 'user-1', expiresAt: 2000000000);
      await storage.clearInstagram();

      final adapter = _FakeAdapter((o) => o.uri.path == _guestPath
          ? _guestSession('guest-1')
          : (200, {'success': true}));
      await agentDio(adapter).get('$_agent/api/jobs/1');

      expect(adapter.requests.last.headers['Authorization'], 'Bearer guest-1');
    });
  });

  group('needsSession', () {
    test('분석·보정·작업 조회는 세션이 필요하다', () {
      for (final path in [
        '/api/jobs/analyze-and-transform',
        '/api/jobs/abc',
        '/api/analyze-and-transform',
        '/api/apply-transform',
        '/api/refine-transform',
        '/api/analyze-user',
        '/api/reference-images/1',
        '/api/firebase-token',
        '/api/me/data',
      ]) {
        expect(needsSession(path), isTrue, reason: path);
      }
    });

    test('세션 발급·Instagram 로그인 경로에는 세션을 받아 붙이지 않는다', () {
      for (final path in [
        '/api/session',
        '/api/session/guest',
        '/api/instagram/exchange-token',
        '/api/instagram/media',
        '/api/instagram/stories',
        '/api/instagram/callback',
        '/health',
        '/health/claude',
      ]) {
        expect(needsSession(path), isFalse, reason: path);
      }
    });

    test('세션 발급 요청은 인터셉터를 거쳐도 세션 발급을 다시 부르지 않는다', () async {
      final adapter =
          _FakeAdapter((o) => (200, {'success': true, 'data': {}}));
      await agentDio(adapter)
          .post('$_agent/api/instagram/exchange-token', data: {'code': 'c'});
      expect(adapter.paths, ['/api/instagram/exchange-token']);
    });
  });

  group('요청 횟수 제한 안내', () {
    test('서버가 보낸 문장(언제 다시 되는지 포함)을 그대로 보여 준다', () {
      const e = ApiException(
        message: 'x',
        statusCode: 429,
        data: {
          'success': false,
          'error': '요청이 너무 많아요. 12분 후 다시 시도해 주세요',
          'error_code': 'rate_limited',
          'retry_after': 700,
        },
      );
      expect(e.userMessage, '요청이 너무 많아요. 12분 후 다시 시도해 주세요');
    });

    test('문장이 없으면 일반 문구로', () {
      const e = ApiException(
        message: 'x',
        statusCode: 429,
        data: {'success': false, 'error_code': 'rate_limited'},
      );
      expect(e.userMessage, '요청이 너무 많습니다. 잠시 후 다시 시도해 주세요');
    });
  });
}
