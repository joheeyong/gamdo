import 'dart:developer' as developer;

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

import '../constants/api_constants.dart';
import '../services/session_service.dart';
import '../services/storage_service.dart';

part 'api_client.g.dart';

@riverpod
Dio dio(Ref ref) {
  final dio = Dio(BaseOptions(
    connectTimeout: const Duration(seconds: 30),
    receiveTimeout: const Duration(minutes: 5),
    headers: {
      'Content-Type': 'application/json',
      'Accept-Encoding': 'gzip',
    },
  ));

  dio.interceptors.add(AuthInterceptor());
  // 디버그 빌드에서만, 요청 주소와 오류만 남긴다. 헤더(세션 토큰)와 본문
  // (인스타 access_token, 수 MB짜리 사진 base64)은 남기지 않고, 주소에 실린
  // 토큰(그래프 API의 ?access_token=)도 가린다.
  if (kDebugMode) {
    dio.interceptors.add(LogInterceptor(
      request: true,
      requestHeader: false,
      requestBody: false,
      responseHeader: false,
      responseBody: false,
      error: true,
      logPrint: (obj) => developer.log(redactTokens('$obj'), name: 'DIO'),
    ));
  }

  return dio;
}

/// gamdo-agent 요청에 인증 헤더를 붙이고, 세션 만료(401 session_invalid)면
/// 한 번 재발급 후 원요청을 1회 재시도한다.
///
/// - 세션 토큰이 있으면 `Bearer <session>`. 없으면 먼저 받아 온다 — Instagram을
///   연결했으면 사용자 세션, 아니면 게스트 세션. 그래도 없으면 기존
///   app_token(하위호환).
/// - 세션 토큰은 gamdo-agent 주소(설정된 proxy URL과 같은 origin)로만 보낸다.
/// - 재발급/재시도는 별도 plain Dio로 해서 인터셉터 재귀를 피한다.
class AuthInterceptor extends Interceptor {
  AuthInterceptor({
    StorageService? storage,
    SessionService? sessionService,
    Dio? retryDio,
  })  : _storage = storage ?? StorageService(),
        _sessionServiceOverride = sessionService,
        _retryDioOverride = retryDio;

  final StorageService _storage;
  final SessionService? _sessionServiceOverride;
  final Dio? _retryDioOverride;

  late final SessionService _sessionService =
      _sessionServiceOverride ?? SessionService(storage: _storage);
  late final Dio _retryDio = _retryDioOverride ?? Dio();

  static const _retriedKey = 'gamdo_session_retried';

  /// 보내기 직전에 세션을 받으려다 실패한 요청. 이 요청이 401을 받았다고 곧바로
  /// 또 발급을 시도해 봐야 같은 실패다.
  static const _ensureFailedKey = 'gamdo_session_ensure_failed';

  @override
  void onRequest(
    RequestOptions options,
    RequestInterceptorHandler handler,
  ) async {
    try {
      final isAgent = await _isGamdoAgent(options.uri);
      var session = isAgent ? await _storage.getSessionToken() : null;
      if (isAgent && session == null && needsSession(options.uri.path)) {
        if (await _sessionService.ensureSession()) {
          session = await _storage.getSessionToken();
        } else {
          options.extra[_ensureFailedKey] = true;
        }
      }
      if (session != null) {
        options.headers['Authorization'] = 'Bearer $session';
      } else if (!_isMetaHost(options.uri)) {
        final token = await _storage.getAppToken();
        if (token != null && token.isNotEmpty) {
          options.headers['Authorization'] = 'Bearer $token';
        }
      }
    } catch (e) {
      developer.log('Auth header failed: $e', name: 'AuthInterceptor');
    }
    handler.next(options);
  }

  @override
  void onError(DioException err, ErrorInterceptorHandler handler) async {
    final options = err.requestOptions;
    final shouldRefresh = err.response?.statusCode == 401 &&
        errorCodeOf(err.response?.data) == 'session_invalid' &&
        options.extra[_retriedKey] != true &&
        options.extra[_ensureFailedKey] != true &&
        !options.uri.path.endsWith(SessionService.sessionPath) &&
        await _isGamdoAgent(options.uri);
    if (!shouldRefresh) {
      handler.next(err);
      return;
    }

    final result = await _sessionService.refreshSession();
    if (result != SessionRefreshResult.refreshed) {
      // instagramTokenInvalid면 SessionService가 이미 로그아웃 이벤트를 보냈다.
      handler.next(err);
      return;
    }

    try {
      final retry = await _retryDio.fetch<dynamic>(await _retryOptions(options));
      handler.resolve(retry);
    } on DioException catch (e) {
      handler.next(e);
    } catch (e) {
      handler.next(err);
    }
  }

  Future<RequestOptions> _retryOptions(RequestOptions options) async {
    final session = await _storage.getSessionToken();
    final data = options.data;
    return options.copyWith(
      // FormData는 한 번 전송되면 재사용할 수 없어 복제한다.
      data: data is FormData ? data.clone() : data,
      headers: {
        ...options.headers,
        if (session != null) 'Authorization': 'Bearer $session',
      },
      extra: {...options.extra, _retriedKey: true},
    );
  }

  Future<bool> _isGamdoAgent(Uri uri) async {
    final proxy = ApiConstants.resolveProxyUrl(await _storage.getProxyUrl());
    return isSameOrigin(uri, Uri.tryParse(proxy));
  }
}

/// 세션을 내밀어야 하는 gamdo-agent 경로인지.
///
/// 세션 발급(`/api/session*`)과 Instagram 로그인·프록시(`/api/instagram/*`)는
/// 서버가 인증 없이 받는다. 여기에 세션을 받아 붙이려 들면 세션 발급 요청이
/// 세션 발급을 기다리는 꼴이 된다.
@visibleForTesting
bool needsSession(String path) {
  if (!path.startsWith('/api/')) return false;
  return !path.startsWith(SessionService.sessionPath) &&
      !path.startsWith('/api/instagram/');
}

/// 두 URI의 scheme/host/port가 같은지.
bool isSameOrigin(Uri a, Uri? b) {
  if (b == null || b.host.isEmpty) return false;
  return a.scheme == b.scheme && a.host == b.host && a.port == b.port;
}

/// Instagram/Meta 호스트에는 앱 토큰을 보내지 않는다.
bool _isMetaHost(Uri uri) {
  final host = uri.host;
  return host == 'instagram.com' ||
      host.endsWith('.instagram.com') ||
      host.endsWith('.cdninstagram.com') ||
      host == 'facebook.com' ||
      host.endsWith('.facebook.com') ||
      host.endsWith('.fbcdn.net');
}

final _tokenInText = RegExp(
  r'((?:access_token|client_secret|code|token)=)[^&\s"]+',
  caseSensitive: false,
);

/// 로그 문자열에서 주소·본문에 실린 토큰 값을 가린다.
@visibleForTesting
String redactTokens(String text) =>
    text.replaceAllMapped(_tokenInText, (m) => '${m[1]}***');
