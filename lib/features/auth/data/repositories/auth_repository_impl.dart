import 'dart:developer' as developer;

import 'package:dio/dio.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../../core/constants/api_constants.dart';
import '../../../../core/services/firebase_service.dart';
import '../../../../core/services/instagram_service.dart';
import '../../../../core/services/local_records_service.dart';
import '../../../../core/services/session_service.dart';
import '../../../../core/services/storage_service.dart';
import '../../domain/entities/instagram_auth.dart';
import '../../domain/repositories/auth_repository.dart';

/// [AuthRepository] 구현체 — InstagramService + StorageService.
class AuthRepositoryImpl implements AuthRepository {
  final Dio _dio;
  final StorageService _storage;
  final SessionService _session;

  /// 이 기기의 분석 기록 정리. null이면 건너뛴다 (기록을 다루지 않는 테스트).
  final LocalRecordsService? _localRecords;

  AuthRepositoryImpl({
    required Dio dio,
    required StorageService storage,
    SessionService? session,
    LocalRecordsService? localRecords,
  })  : _dio = dio,
        _storage = storage,
        _session = session ?? SessionService(storage: storage),
        _localRecords = localRecords;

  @override
  Future<InstagramAuth> restoreSession() async {
    final token = await _storage.getInstagramToken();
    final userId = await _storage.getInstagramUserId();
    final username = await _storage.getInstagramUsername();

    if (token != null && token.isNotEmpty) {
      // 주인 칸이 생기기 전(v4 이전)에 만든 기록을 지금 계정 것으로 돌린다.
      await _claimLocalRecords(userId);
      return InstagramAuth(
        isConnected: true,
        accessToken: token,
        userId: userId,
        username: username,
      );
    }
    return const InstagramAuth();
  }

  @override
  Future<SessionValidation> validateSession() async {
    final token = await _storage.getInstagramToken();
    if (token == null || token.isEmpty) return SessionValidation.loggedOut;

    // 세션이 없거나 7일 이내 만료면 재발급. 구버전 서버(404)·오프라인은 조용히 통과.
    final result = await _session.refreshIfNeeded();
    if (result == SessionRefreshResult.instagramTokenInvalid) {
      return SessionValidation.loggedOut;
    }

    final userId = await _storage.getInstagramUserId();
    final signedIn = await _session.signInFirebase(userId);
    return signedIn
        ? SessionValidation.firebaseSignedIn
        : SessionValidation.connected;
  }

  @override
  Future<InstagramAuth> login() async {
    final prefs = await SharedPreferences.getInstance();
    final proxyUrl =
        ApiConstants.resolveProxyUrl(prefs.getString('proxy_url'));

    final service = InstagramService(
      dio: _dio,
      serverBaseUrl: proxyUrl,
    );

    // 1. OAuth 웹뷰로 authorization code 획득
    final code = await service.authenticate();

    // 2. 서버에서 access_token 교환
    final tokenData = await service.exchangeToken(code);
    final accessToken = tokenData['access_token'] as String;
    final userId = tokenData['user_id']?.toString() ?? '';

    // 3. 프로필 조회 (username)
    String? username;
    try {
      final profile = await service.fetchProfile(accessToken);
      username = profile['username'] as String?;
    } catch (e) {
      developer.log('Profile fetch failed: $e', name: 'AuthRepository');
    }

    // 4. 로컬에 저장
    await _storage.setInstagramToken(accessToken);
    await _storage.setInstagramUserId(userId);
    if (username != null) {
      await _storage.setInstagramUsername(username);
    }

    // 이 기기에 다른 계정의 기록이 남아 있으면 지운다 (토큰 만료로 연결이 끊긴
    // 뒤 다른 계정으로 연결한 경우). 연결 전에 만든 기록은 이 계정 것이 된다.
    await _adoptLocalRecords(userId);

    // 5. gamdo-agent 세션 저장 (세션 미설정/구버전 서버면 필드가 없다)
    //    → 없으면 /api/session으로 한 번 시도. 이어서 Firebase Auth 로그인.
    //    모두 실패해도 로그인 자체는 성공으로 둔다.
    await _storage.clearSession();
    if (!await _session.saveSessionFrom(tokenData)) {
      await _session.refreshSession();
    }
    await _session.signInFirebase(userId);

    return InstagramAuth(
      isConnected: true,
      accessToken: accessToken,
      userId: userId,
      username: username,
    );
  }

  @override
  Future<void> logout() async {
    // 연결 해제는 데이터 삭제를 겸한다 (Meta 플랫폼 정책). 서버의 대표 사진과
    // Firebase의 스타일 프로필·피드백을 먼저 지우고, 그다음 로그인 정보를 지운다.
    // 세션·Firebase 로그인이 있어야 지울 수 있으므로 순서가 중요하다.
    // 삭제가 실패해도 연결 해제는 진행한다 — 서버 쪽은 Meta의 연결 해제·데이터 삭제
    // 콜백으로도 지워진다.
    // 이 기기의 분석 기록·사진은 네트워크와 무관하게 지울 수 있으므로 마지막에
    // 반드시 지운다. 남겨 두면 다음에 연결하는 다른 계정에게 그대로 보인다.
    final userId = await _storage.getInstagramUserId();
    await _deleteServerData();
    if (userId != null && userId.isNotEmpty) {
      try {
        await FirebaseService().deleteStyleProfile(userId);
      } catch (e) {
        developer.log('Firebase data delete failed: $e', name: 'AuthRepository');
      }
    }
    await _storage.clearInstagram();
    await SessionService.signOutFirebase();
    await _deleteLocalRecords();
  }

  Future<void> _claimLocalRecords(String? userId) async {
    if (userId == null || userId.isEmpty) return;
    try {
      await _localRecords?.claimUnowned(userId);
    } catch (e) {
      developer.log('Local records claim failed: $e', name: 'AuthRepository');
    }
  }

  Future<void> _adoptLocalRecords(String userId) async {
    if (userId.isEmpty) return;
    try {
      await _localRecords?.deleteOwnedByOthers(userId);
      await _localRecords?.claimUnowned(userId);
    } catch (e) {
      // 정리 실패가 로그인을 막지는 않는다
      developer.log('Local records adopt failed: $e', name: 'AuthRepository');
    }
  }

  Future<void> _deleteLocalRecords() async {
    try {
      final deleted = await _localRecords?.deleteAll();
      developer.log('Local records deleted: $deleted', name: 'AuthRepository');
    } catch (e) {
      developer.log('Local records delete failed: $e', name: 'AuthRepository');
    }
  }

  Future<void> _deleteServerData() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final base = ApiConstants.resolveProxyUrl(prefs.getString('proxy_url'));
      await _dio.delete('$base/api/me/data');
    } catch (e) {
      developer.log('Server data delete failed: $e', name: 'AuthRepository');
    }
  }
}
