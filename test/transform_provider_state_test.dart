import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gamdo/core/providers/style_profile_provider.dart';
import 'package:gamdo/core/network/api_exception.dart';
import 'package:gamdo/core/services/analytics_service.dart';
import 'package:gamdo/core/services/image_service.dart';
import 'package:gamdo/features/analysis/di/analysis_providers.dart';
import 'package:gamdo/features/analysis/domain/entities/analysis_job_progress.dart';
import 'package:gamdo/features/analysis/domain/repositories/analysis_repository.dart';
import 'package:gamdo/features/analysis/domain/repositories/transform_repository.dart';
import 'package:gamdo/features/analysis/presentation/providers/transform_provider.dart';
import 'package:gamdo/features/auth/presentation/providers/auth_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

typedef _Result = ({
  String analysisJson,
  String imagePath,
  Map<String, dynamic> fullResult
});

class _FakeImageService extends ImageService {
  /// true면 processImage가 실패한다 (로컬 이미지 처리 오류).
  bool fail = false;

  @override
  Future<({File file, String base64})> processImage(File originalFile) async {
    if (fail) throw const FileSystemException('decode failed');
    return (file: originalFile, base64: 'FULL');
  }

  @override
  Future<String> processPreviewImage(File originalFile) async => 'PREVIEW';
}

/// 로그인·로그아웃을 테스트에서 흉내 낸다.
class _FakeAuthNotifier extends InstagramAuthNotifier {
  void setUser(String? userId) => state = userId == null
      ? const InstagramAuth()
      : InstagramAuth(isConnected: true, userId: userId, accessToken: 't');
}

/// 호출마다 [next]가 돌려주는 Future를 결과로 쓴다.
class _FakeAnalysisRepository implements AnalysisRepository {
  Future<_Result> Function(File imageFile, CancelToken? token) next =
      (f, t) async => throw UnimplementedError();

  /// 마지막 analyzeAndTransformRecord 호출이 받은 피부 보정 설정.
  bool? lastSkinRetouchEnabled;

  /// 마지막 analyzeAndTransformRecord 호출이 받은 압축본 (다시 압축하지 않게).
  ({File file, String base64})? lastProcessedImage;

  /// fetchReferenceImages가 돌려줄 대표 사진.
  List<String> referenceImages = [];
  int referenceFetches = 0;

  /// 마지막 analyzeAndTransformRecord 호출이 받은 style_profile.
  Map<String, dynamic>? lastStyleProfile;

  /// 마지막 analyzeAndTransformRecord 호출이 받은 진행 콜백.
  void Function(AnalysisJobProgress progress)? lastOnProgress;

  @override
  Future<_Result> analyzeAndTransform({
    required File imageFile,
    Map<String, dynamic>? styleProfile,
    String userId = '',
    bool reshapeEnabled = false,
    bool skinRetouchEnabled = true,
    CancelToken? cancelToken,
  }) =>
      next(imageFile, cancelToken);

  @override
  Future<AnalyzeRecordResult> analyzeAndTransformRecord({
    required File imageFile,
    ({File file, String base64})? processedImage,
    Map<String, dynamic>? styleProfile,
    String userId = '',
    bool reshapeEnabled = false,
    bool skinRetouchEnabled = true,
    CancelToken? cancelToken,
    int? recordId,
    void Function(AnalysisJobProgress progress)? onProgress,
  }) async {
    lastOnProgress = onProgress;
    lastSkinRetouchEnabled = skinRetouchEnabled;
    lastProcessedImage = processedImage;
    lastStyleProfile = styleProfile;
    final r = await next(imageFile, cancelToken);
    return (
      recordId: recordId ?? 1,
      analysisJson: r.analysisJson,
      imagePath: r.imagePath,
      fullResult: r.fullResult,
    );
  }

  @override
  Future<SavedAnalysis?> loadRecord(int recordId) async => null;

  @override
  Future<void> updateStoredAutoEdits(
      int recordId, Map<String, dynamic>? autoEdits) async {}

  /// updateStoredParams가 받은 값 (기록 id → 값).
  final storedParams = <int, Map<String, dynamic>>{};

  @override
  Future<void> updateStoredParams(
          int recordId, Map<String, dynamic> params) async =>
      storedParams[recordId] = params;

  @override
  Future<List<String>> fetchReferenceImages(String userId) async {
    referenceFetches++;
    return referenceImages;
  }

  @override
  Future<Map<String, dynamic>> analyzeUser({
    List<Map<String, dynamic>> posts = const [],
    List<Map<String, dynamic>> feeds = const [],
    List<Map<String, dynamic>> stories = const [],
    String userId = '',
  }) async =>
      {};
}

class _FakeTransformRepository implements TransformRepository {
  /// 다음 applyManualTransform 한 번의 결과 (늦게 오는 응답 흉내). 취소 토큰은 무시한다.
  Future<Map<String, dynamic>> Function()? nextManual;
  TransformParams? lastParams;
  Map<String, dynamic>? lastRegionParams;
  bool fail = false;

  @override
  Future<Map<String, dynamic>> applyManualTransform({
    File? imageFile,
    String? imageBase64,
    bool preview = false,
    required TransformParams params,
    Map<String, dynamic>? autoEdits,
    Map<String, dynamic>? regionParams,
    List<dynamic>? toneCurvePoints,
    CancelToken? cancelToken,
  }) async {
    lastParams = params;
    lastRegionParams = regionParams;
    final delayed = nextManual;
    if (delayed != null) {
      nextManual = null;
      return delayed();
    }
    if (fail) throw Exception('network');
    return {'success': true, 'image_base64': base64Encode([9, 9, 9])};
  }

  /// refine이 돌려줄 결과. 기본은 밝기만 0.1 올린다.
  Future<RefineResult> Function(TransformParams params, String request)
      nextRefine = (params, request) async => RefineResult(
            params: params.copyWith(brightness: params.brightness + 0.1),
            changed: const ['brightness'],
            comment: '밝게 했어요',
          );
  List<String>? lastRefineHistory;
  bool? lastRefineReshape;

  @override
  Future<RefineResult> refine({
    required Uint8List resultImage,
    required TransformParams params,
    required String request,
    required String userId,
    List<String> history = const [],
    bool reshapeEnabled = true,
    bool skinRetouchEnabled = true,
    CancelToken? cancelToken,
  }) {
    lastRefineHistory = history;
    lastRefineReshape = reshapeEnabled;
    return nextRefine(params, request);
  }
}

_Result _result(String savedPath,
        {Map<String, dynamic>? params,
        Map<String, dynamic>? analysis,
        String? comment,
        List<int> bytes = const [1, 2, 3]}) =>
    (
      analysisJson: jsonEncode(analysis ?? {}),
      imagePath: savedPath,
      fullResult: {
        'success': true,
        'image_base64': base64Encode(bytes),
        'params': params ?? <String, dynamic>{},
        'params_comment': ?comment,
        'analysis': analysis ?? <String, dynamic>{},
      },
    );

void main() {
  late _FakeAnalysisRepository analysisRepo;
  late _FakeTransformRepository transformRepo;
  late _FakeImageService imageService;
  late ProviderContainer container;
  late List<String> events;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    analysisRepo = _FakeAnalysisRepository();
    transformRepo = _FakeTransformRepository();
    imageService = _FakeImageService();
    events = [];
    AnalyticsService.instance.debugEventSink = (name, params) => events.add(
        name == 'analysis_fail' ? '$name:${params?['reason']}' : name);
    container = ProviderContainer(overrides: [
      analysisRepositoryDIProvider.overrideWithValue(analysisRepo),
      transformRepositoryProvider.overrideWithValue(transformRepo),
      imageServiceProvider.overrideWithValue(imageService),
      instagramAuthProvider.overrideWith(_FakeAuthNotifier.new),
    ]);
  });

  tearDown(() {
    AnalyticsService.instance.debugEventSink = null;
    container.dispose();
  });

  TransformNotifier notifier() => container.read(transformProvider.notifier);
  TransformState state() => container.read(transformProvider);

  test('새 사진을 분석하면 이전 사진의 영역 보정·톤 커브·설명이 남지 않는다', () async {
    analysisRepo.next = (f, t) async => _result(
          '/saved/a.jpg',
          params: {
            'brightness': 0.2,
            'tone_curve_points': [
              [0.0, 0.1],
              [1.0, 0.9],
            ],
          },
          analysis: {
            'regionParams': {'sky': <String, dynamic>{}},
            'autoEdits': {'straighten': 1.0},
          },
          comment: '이전 사진 설명',
        );
    await notifier().analyzeAndTransform(File('/picked/a.jpg'));
    expect(state().regionParams, isNotNull);
    expect(state().toneCurvePoints, isNotNull);
    expect(state().paramsComment, '이전 사진 설명');

    analysisRepo.next = (f, t) async => _result('/saved/b.jpg');
    await notifier().analyzeAndTransform(File('/picked/b.jpg'));

    expect(state().status, TransformStatus.ready);
    expect(state().regionParams, isNull);
    expect(state().autoEdits, isNull);
    expect(state().toneCurvePoints, isNull);
    expect(state().paramsComment, isNull);
    expect(state().params.brightness, 0.0);
  });

  test('이전 사진의 보정 적용 응답이 늦게 와도 새 사진 결과를 덮어쓰지 않는다', () async {
    analysisRepo.next = (f, t) async => _result('/saved/a.jpg', bytes: [1, 1, 1]);
    await notifier().analyzeAndTransform(File('/picked/a.jpg'));

    final late = Completer<Map<String, dynamic>>();
    transformRepo.nextManual = () => late.future;
    final pending = notifier()
        .applyManual(File('/picked/a.jpg'), state().params.copyWith(brightness: 0.3));
    await Future<void>.delayed(Duration.zero);
    expect(state().status, TransformStatus.applyingManual);

    analysisRepo.next = (f, t) async => _result('/saved/b.jpg', bytes: [4, 4, 4]);
    await notifier().analyzeAndTransform(File('/picked/b.jpg'));

    late.complete({'success': true, 'image_base64': base64Encode([7, 7, 7])});
    await pending;

    expect(state().transformedImageBytes, [4, 4, 4]);
    expect(state().status, TransformStatus.ready);
  });

  test('이전 슬라이더 요청이 나중에 실패해도 새 요청 상태에 오류를 띄우지 않는다', () async {
    analysisRepo.next = (f, t) async => _result('/saved/a.jpg');
    await notifier().analyzeAndTransform(File('/picked/a.jpg'));

    final late = Completer<Map<String, dynamic>>();
    transformRepo.nextManual = () => late.future;
    final first = notifier()
        .applyManual(File('/picked/a.jpg'), state().params.copyWith(brightness: 0.3));
    await Future<void>.delayed(Duration.zero);
    expect(transformRepo.nextManual, isNull, reason: '첫 요청이 늦은 응답을 가져갔어야 한다');
    await notifier()
        .applyManual(File('/picked/a.jpg'), state().params.copyWith(brightness: 0.5));

    late.completeError(Exception('network'));
    await first;

    expect(state().errorMessage, isNull);
    expect(state().transformedImageBytes, [9, 9, 9]);
  });

  test('피부 보정이 꺼져 있으면 분석에 false를, 슬라이더 미리보기엔 피부 값 0을 보낸다',
      () async {
    SharedPreferences.setMockInitialValues({'skin_retouch_enabled': false});
    analysisRepo.next = (f, t) async => _result(
          '/saved/a.jpg',
          params: {'brightness': 0.2, 'skin_smoothing': 0.4},
          analysis: {
            'regionParams': {
              'face': {'skin_smoothing': 0.3, 'blemish_removal': 0.2},
            },
          },
        );
    await notifier().analyzeAndTransform(File('/picked/a.jpg'));
    expect(analysisRepo.lastSkinRetouchEnabled, isFalse);

    await notifier().applyManual(
      File('/picked/a.jpg'),
      state().params.copyWith(blemishRemoval: 0.5, brightness: 0.3),
    );
    expect(transformRepo.lastParams!.skinSmoothing, 0.0);
    expect(transformRepo.lastParams!.blemishRemoval, 0.0);
    expect(transformRepo.lastParams!.brightness, 0.3);
    expect(transformRepo.lastRegionParams, {
      'face': {'skin_smoothing': 0.0, 'blemish_removal': 0.0},
    });
  });

  test('분석에 쓴 압축본을 저장소에 그대로 넘긴다 (같은 사진을 두 번 압축하지 않는다)',
      () async {
    analysisRepo.next = (f, t) async => _result('/saved/a.jpg');
    await notifier().analyzeAndTransform(File('/picked/a.jpg'));
    expect(analysisRepo.lastProcessedImage?.base64, 'FULL');
  });

  test('얼굴/체형 보정이 꺼져 있으면(기본) 미리보기·저장 모두 체형 값을 0으로 보낸다',
      () async {
    analysisRepo.next = (f, t) async => _result(
          '/saved/a.jpg',
          params: {'brightness': 0.2, 'face_slim': 0.3, 'leg_stretch': 0.2},
        );
    await notifier().analyzeAndTransform(File('/picked/a.jpg'));

    await notifier().applyManual(File('/picked/a.jpg'), state().params);
    expect(transformRepo.lastParams!.faceSlim, 0.0);
    expect(transformRepo.lastParams!.legStretch, 0.0);
    expect(transformRepo.lastParams!.brightness, 0.2);

    await notifier().renderForExport(File('/picked/a.jpg'));
    expect(transformRepo.lastParams!.faceSlim, 0.0);
    expect(transformRepo.lastParams!.legStretch, 0.0);
  });

  test('얼굴/체형 보정을 켜 두면 체형 값을 그대로 보낸다', () async {
    SharedPreferences.setMockInitialValues({'reshape_enabled': true});
    analysisRepo.next = (f, t) async =>
        _result('/saved/a.jpg', params: {'face_slim': 0.3});
    await notifier().analyzeAndTransform(File('/picked/a.jpg'));

    await notifier().renderForExport(File('/picked/a.jpg'));
    expect(transformRepo.lastParams!.faceSlim, 0.3);
  });

  test('로그아웃(계정 변경)하면 대표 사진·변형 결과를 비운다', () async {
    final auth =
        container.read(instagramAuthProvider.notifier) as _FakeAuthNotifier;
    container.read(transformProvider); // listen 등록
    auth.setUser('u1');
    analysisRepo.referenceImages = [base64Encode([5])];
    await notifier().loadReferenceImages();
    expect(state().referenceImages, hasLength(1));

    auth.setUser(null);
    expect(state().referenceImages, isNull);
    expect(state().status, TransformStatus.idle);
  });

  test('force면 이미 받은 대표 사진도 다시 받는다 (스타일 분석 완료 후)', () async {
    final auth =
        container.read(instagramAuthProvider.notifier) as _FakeAuthNotifier;
    auth.setUser('u1');
    analysisRepo.referenceImages = [base64Encode([5])];
    await notifier().loadReferenceImages();
    await notifier().loadReferenceImages();
    expect(analysisRepo.referenceFetches, 1);

    analysisRepo.referenceImages = [base64Encode([6]), base64Encode([7])];
    await notifier().loadReferenceImages(force: true);
    expect(analysisRepo.referenceFetches, 2);
    expect(state().referenceImages, hasLength(2));
  });

  test('피부 보정이 켜져 있으면(기본) 분석에 true를 보내고 피부 값을 그대로 쓴다',
      () async {
    analysisRepo.next = (f, t) async =>
        _result('/saved/a.jpg', params: {'skin_smoothing': 0.4});
    await notifier().analyzeAndTransform(File('/picked/a.jpg'));
    expect(analysisRepo.lastSkinRetouchEnabled, isTrue);

    await notifier().applyManual(File('/picked/a.jpg'), state().params);
    expect(transformRepo.lastParams!.skinSmoothing, 0.4);
  });

  test('보정 스타일을 직접 고르면 분석·기록 복원 폴백 모두 trendCategory를 바꿔 보낸다',
      () async {
    SharedPreferences.setMockInitialValues({'edit_style': 'flash_digicam'});
    final stored = <String, dynamic>{'trendCategory': 'warm_film', 'tone': 'warm'};
    container.read(userStyleProfileProvider.notifier).state = stored;
    analysisRepo.next = (f, t) async => _result('/saved/a.jpg');

    await notifier().analyzeAndTransform(File('/picked/a.jpg'));
    expect(analysisRepo.lastStyleProfile, {
      'trendCategory': 'flash_digicam',
      'tone': 'warm',
      'styleSource': 'manual',
    });
    expect(state().appliedStyleName, '플래시·디카');
    // 저장된 프로필은 그대로
    expect(container.read(userStyleProfileProvider),
        {'trendCategory': 'warm_film', 'tone': 'warm'});

    // 재현 정보 없는 기록 → 분석으로 폴백해도 같은 프로필
    analysisRepo.lastStyleProfile = null;
    await notifier().openRecord(7, File('/picked/a.jpg'));
    expect(analysisRepo.lastStyleProfile?['trendCategory'], 'flash_digicam');
    expect(analysisRepo.lastStyleProfile?['styleSource'], 'manual');
  });

  test('프로필이 없고 스타일을 골랐으면 trendCategory·styleSource만 보낸다', () async {
    SharedPreferences.setMockInitialValues({'edit_style': 'bw_grain'});
    analysisRepo.next = (f, t) async => _result('/saved/a.jpg');
    await notifier().analyzeAndTransform(File('/picked/a.jpg'));
    expect(analysisRepo.lastStyleProfile,
        {'trendCategory': 'bw_grain', 'styleSource': 'manual'});
  });

  test('자동(기본)이면 프로필을 그대로(없으면 null) 보낸다', () async {
    analysisRepo.next = (f, t) async => _result('/saved/a.jpg');
    await notifier().analyzeAndTransform(File('/picked/a.jpg'));
    expect(analysisRepo.lastStyleProfile, isNull);
    expect(state().appliedStyleName, isNull);

    final stored = <String, dynamic>{'trendCategory': 'warm_film'};
    container.read(userStyleProfileProvider.notifier).state = stored;
    await notifier().analyzeAndTransform(File('/picked/b.jpg'));
    expect(analysisRepo.lastStyleProfile, same(stored));
  });

  test('결과가 어떤 사진의 것인지 원본·저장 경로로 판별한다', () async {
    analysisRepo.next = (f, t) async => _result('/saved/a.jpg');
    await notifier().analyzeAndTransform(File('/picked/a.jpg'));

    expect(state().belongsTo('/picked/a.jpg'), isTrue);
    expect(state().belongsTo('/saved/a.jpg'), isTrue);
    expect(state().belongsTo('/saved/other.jpg'), isFalse);
    expect(const TransformState().belongsTo('/saved/a.jpg'), isFalse);
  });

  test('분석을 취소하면 idle로 돌아가고, 늦게 온 응답이 상태를 덮지 않는다', () async {
    final completer = Completer<_Result>();
    CancelToken? seen;
    analysisRepo.next = (f, t) {
      seen = t;
      return completer.future;
    };

    final future = notifier().analyzeAndTransform(File('/picked/a.jpg'));
    await Future<void>.delayed(Duration.zero);
    expect(state().status, TransformStatus.loadingAutoTransform);

    notifier().cancelAutoTransform();
    expect(state().status, TransformStatus.idle);
    expect(seen?.isCancelled, isTrue);

    completer.complete(_result('/saved/a.jpg'));
    expect(await future, isNull);
    expect(state().status, TransformStatus.idle);
    expect(state().transformedImageBytes, isNull);
  });

  test('재시도에 밀린 이전 요청의 실패가 새 요청의 로딩 상태를 덮지 않는다', () async {
    final first = Completer<_Result>();
    final second = Completer<_Result>();
    var call = 0;
    analysisRepo.next = (f, t) => (++call == 1 ? first : second).future;

    final f1 = notifier().analyzeAndTransform(File('/picked/a.jpg'));
    await Future<void>.delayed(Duration.zero);
    final f2 = notifier().analyzeAndTransform(File('/picked/a.jpg'));
    await Future<void>.delayed(Duration.zero);

    first.completeError(Exception('old request failed'));
    expect(await f1, isNull);
    expect(state().status, TransformStatus.loadingAutoTransform);
    expect(state().errorMessage, isNull);

    second.complete(_result('/saved/a.jpg'));
    expect(await f2, isNotNull);
    expect(state().status, TransformStatus.ready);
  });

  test('저장용 재렌더링에 auto_wb/denoise/background_blur가 실린다', () async {
    analysisRepo.next = (f, t) async => _result('/saved/a.jpg', params: {
          'auto_wb': 0.6,
          'denoise': 0.4,
          'background_blur': 0.25,
        });
    await notifier().analyzeAndTransform(File('/picked/a.jpg'));

    final bytes = await notifier().renderForExport(File('/picked/a.jpg'));
    expect(bytes, Uint8List.fromList([9, 9, 9]));
    expect(transformRepo.lastParams?.autoWb, 0.6);
    expect(transformRepo.lastParams?.denoise, 0.4);
    expect(transformRepo.lastParams?.backgroundBlur, 0.25);
  });

  test('재렌더링 실패 시 화면의 After가 최종 화질이면 그걸 쓴다', () async {
    analysisRepo.next = (f, t) async => _result('/saved/a.jpg', bytes: [7, 7]);
    await notifier().analyzeAndTransform(File('/picked/a.jpg'));

    transformRepo.fail = true;
    final bytes = await notifier().renderForExport(File('/picked/a.jpg'));
    expect(bytes, Uint8List.fromList([7, 7]));
  });

  test('미리보기 바이트뿐이면 재렌더링 실패를 null로 알린다', () async {
    analysisRepo.next = (f, t) async => _result('/saved/a.jpg');
    await notifier().analyzeAndTransform(File('/picked/a.jpg'));
    // 슬라이더 미리보기로 바이트가 저해상도로 바뀐 상태
    await notifier()
        .applyManual(File('/picked/a.jpg'), state().params.copyWith(brightness: 0.3));

    transformRepo.fail = true;
    expect(await notifier().renderForExport(File('/picked/a.jpg')), isNull);
  });

  test('분석 진행 단계가 로딩 중 상태에 반영되고, 밀린 요청의 알림은 무시된다', () async {
    final first = Completer<_Result>();
    analysisRepo.next = (f, t) => first.future;
    final f1 = notifier().analyzeAndTransform(File('/picked/a.jpg'));
    await pumpEventQueue();
    final oldProgress = analysisRepo.lastOnProgress!;

    oldProgress(const AnalysisJobProgress(
      stage: AnalysisJobStage.analyzing,
      elapsed: Duration(seconds: 3),
    ));
    expect(state().status, TransformStatus.loadingAutoTransform);
    expect(state().analysisProgress?.stage, AnalysisJobStage.analyzing);
    expect(state().analysisProgress?.elapsed, const Duration(seconds: 3));

    // 새 요청이 시작되면 진행 상황도 비워지고, 이전 요청의 알림은 버린다
    final second = Completer<_Result>();
    analysisRepo.next = (f, t) => second.future;
    final f2 = notifier().analyzeAndTransform(File('/picked/b.jpg'));
    await pumpEventQueue();
    expect(state().analysisProgress, isNull);
    oldProgress(const AnalysisJobProgress(stage: AnalysisJobStage.rendering));
    expect(state().analysisProgress, isNull);

    analysisRepo.lastOnProgress!(
        const AnalysisJobProgress(stage: AnalysisJobStage.rendering));
    expect(state().analysisProgress?.stage, AnalysisJobStage.rendering);

    first.complete(_result('/saved/a.jpg'));
    second.complete(_result('/saved/b.jpg'));
    await Future.wait([f1, f2]);
    expect(state().status, TransformStatus.ready);
  });

  group('분석 퍼널 이벤트 (모든 fail/success 앞에 start가 하나)', () {
    test('성공하면 start → success', () async {
      analysisRepo.next = (f, t) async => _result('/saved/a.jpg');
      await notifier().analyzeAndTransform(File('/picked/a.jpg'));
      expect(events, ['analysis_start', 'analysis_success']);
    });

    test('로컬 이미지 처리가 실패해도 start → fail로 짝이 맞는다', () async {
      imageService.fail = true;
      await notifier().analyzeAndTransform(File('/picked/a.jpg'));
      expect(state().status, TransformStatus.error);
      expect(events, ['analysis_start', 'analysis_fail:unknown']);
    });

    test('서버 오류는 start → fail(server/network)', () async {
      analysisRepo.next = (f, t) async => throw DioException(
            requestOptions: RequestOptions(path: '/x'),
            type: DioExceptionType.connectionError,
          );
      await notifier().analyzeAndTransform(File('/picked/a.jpg'));
      expect(events, ['analysis_start', 'analysis_fail:network']);
    });

    test('새 요청에 밀린 실행은 fail을 남기지 않는다', () async {
      final first = Completer<_Result>();
      var call = 0;
      analysisRepo.next = (f, t) async =>
          ++call == 1 ? first.future : _result('/saved/b.jpg');

      final f1 = notifier().analyzeAndTransform(File('/picked/a.jpg'));
      await pumpEventQueue();
      await notifier().analyzeAndTransform(File('/picked/b.jpg'));
      first.completeError(Exception('old request failed'));
      await f1;

      expect(events,
          ['analysis_start', 'analysis_start', 'analysis_success']);
    });

    test('이미지 처리 전에 밀린 실행은 아무 이벤트도 남기지 않는다', () async {
      analysisRepo.next = (f, t) async => _result('/saved/b.jpg');
      // 두 호출을 같은 틱에 시작 — 첫 실행은 스타일을 정하는 await에서 밀린다
      final f1 = notifier().analyzeAndTransform(File('/picked/a.jpg'));
      final f2 = notifier().analyzeAndTransform(File('/picked/b.jpg'));
      expect(await f1, isNull);
      expect(await f2, isNotNull);
      expect(events, ['analysis_start', 'analysis_success']);
    });

    test('취소하면 fail을 남기지 않는다', () async {
      final completer = Completer<_Result>();
      analysisRepo.next = (f, t) {
        t?.whenCancel.then((_) => completer.completeError(DioException(
              requestOptions: RequestOptions(path: '/x'),
              type: DioExceptionType.cancel,
            )));
        return completer.future;
      };
      final future = notifier().analyzeAndTransform(File('/picked/a.jpg'));
      await pumpEventQueue();
      notifier().cancelAutoTransform();
      expect(await future, isNull);
      expect(events, ['analysis_start']);
    });
  });

  group('결과 다듬기', () {
    final photo = File('/picked/a.jpg');

    Future<void> analyze() async {
      analysisRepo.next = (f, t) async => _result(
            '/saved/a.jpg',
            params: {
              'brightness': 0.2,
              'tone_curve_points': [
                [0.0, 0.1],
                [1.0, 0.9],
              ],
            },
          );
      await notifier().analyzeAndTransform(photo);
    }

    test('고친 값으로 원본에서 다시 그리고 기록에 남긴다', () async {
      await analyze();
      await notifier().refine(photo, '좀 더 밝게');

      expect(state().status, TransformStatus.ready);
      expect(state().params.brightness, closeTo(0.3, 1e-9));
      expect(transformRepo.lastParams!.brightness, closeTo(0.3, 1e-9));
      expect(state().transformedImageBytes, [9, 9, 9]);
      expect(state().refineComment, '밝게 했어요');
      expect(state().refineHistory, ['좀 더 밝게']);
      final stored = analysisRepo.storedParams[1]!;
      expect(stored['brightness'], closeTo(0.3, 1e-9));
      // 톤 커브 제어점을 잃지 않는다 — 다시 열었을 때 같은 사진이 나와야 한다
      expect(stored['tone_curve_points'], isNotNull);
      expect(events, contains('refine'));
    });

    test('다시 그리기가 실패하면 다듬기 전 값으로 돌리고 기록에 남기지 않는다', () async {
      await analyze();
      transformRepo.fail = true;
      await notifier().refine(photo, '좀 더 밝게');

      expect(state().status, TransformStatus.ready);
      expect(state().params.brightness, closeTo(0.2, 1e-9));
      expect(state().refineUndo, isEmpty);
      expect(state().refineHistory, isEmpty);
      expect(state().refineComment, isNull);
      expect(state().errorMessage, isNotNull);
      expect(state().transformedImageBytes, [1, 2, 3]);
      expect(analysisRepo.storedParams[1], isNull);
    });

    test('되돌리기 다시 그리기가 실패하면 지금 값을 유지하고 기록도 그대로 둔다', () async {
      await analyze();
      await notifier().refine(photo, '좀 더 밝게');
      final stored = Map.of(analysisRepo.storedParams[1]!);
      transformRepo.fail = true;
      await notifier().undoRefine(photo);

      expect(state().params.brightness, closeTo(0.3, 1e-9));
      expect(state().refineUndo, hasLength(1));
      expect(state().refineHistory, ['좀 더 밝게']);
      expect(state().errorMessage, isNotNull);
      expect(analysisRepo.storedParams[1], stored);
    });

    test('다시 그리는 사이 다른 사진을 열면 그 기록에 다듬은 값을 쓰지 않는다', () async {
      await analyze();
      final late = Completer<Map<String, dynamic>>();
      transformRepo.nextManual = () => late.future;
      final refining = notifier().refine(photo, '좀 더 밝게');
      for (var i = 0; i < 5 && transformRepo.nextManual != null; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(transformRepo.nextManual, isNull);

      analysisRepo.next = (f, t) async => _result('/saved/b.jpg', bytes: [4, 4, 4]);
      await notifier().analyzeAndTransform(File('/picked/b.jpg'));
      final storedBefore = Map.of(analysisRepo.storedParams);
      late.complete({'success': true, 'image_base64': base64Encode([7, 7, 7])});
      await refining;

      expect(state().transformedImageBytes, [4, 4, 4]);
      // 버려진 다듬기가 새 사진의 기록에 값을 쓰면 안 된다
      expect(analysisRepo.storedParams, storedBefore);
    });

    test('앞선 요청을 맥락으로 넘기고 설정을 따른다', () async {
      await analyze();
      await notifier().refine(photo, '따뜻하게');
      await notifier().refine(photo, '조금 더');
      expect(transformRepo.lastRefineHistory, ['따뜻하게']);
      expect(transformRepo.lastRefineReshape, isFalse); // 기본은 꺼짐
      expect(state().refineHistory, ['따뜻하게', '조금 더']);
    });

    test('되돌리기는 AI 없이 직전 값으로 다시 그린다', () async {
      await analyze();
      await notifier().refine(photo, '밝게');
      await notifier().undoRefine(photo);

      expect(state().params.brightness, closeTo(0.2, 1e-9));
      expect(transformRepo.lastParams!.brightness, closeTo(0.2, 1e-9));
      expect(state().refineUndo, isEmpty);
      expect(state().refineHistory, isEmpty);
      expect(analysisRepo.storedParams[1]!['brightness'], closeTo(0.2, 1e-9));
    });

    test('바꿀 것이 없으면 값을 그대로 두고 이유를 보여 준다', () async {
      await analyze();
      transformRepo.nextRefine = (params, request) async => RefineResult(
            params: params,
            unsupported: '자르기는 할 수 없어요',
          );
      final drawsBefore = transformRepo.lastParams;
      await notifier().refine(photo, '잘라줘');

      expect(state().status, TransformStatus.ready);
      expect(state().refineUnsupported, '자르기는 할 수 없어요');
      expect(state().refineUndo, isEmpty);
      expect(identical(transformRepo.lastParams, drawsBefore), isTrue);
      expect(analysisRepo.storedParams, isEmpty);
    });

    test('실패하면 값은 그대로, 오류 문구만 띄운다', () async {
      await analyze();
      transformRepo.nextRefine = (params, request) async =>
          throw const ApiException(message: '요청이 많아요', userFacing: true);
      await notifier().refine(photo, '밝게');
      expect(state().status, TransformStatus.ready);
      expect(state().errorMessage, '요청이 많아요');
      expect(state().params.brightness, closeTo(0.2, 1e-9));
    });

    test('기다리는 사이 새 사진을 분석하면 늦게 온 결과를 버린다', () async {
      await analyze();
      final gate = Completer<RefineResult>();
      transformRepo.nextRefine = (params, request) => gate.future;
      final pending = notifier().refine(photo, '밝게');

      analysisRepo.next = (f, t) async => _result('/saved/b.jpg');
      await notifier().analyzeAndTransform(File('/picked/b.jpg'));
      gate.complete(RefineResult(
        params: const TransformParams(brightness: 0.9),
        changed: const ['brightness'],
      ));
      await pending;

      expect(state().sourceImagePath, '/picked/b.jpg');
      expect(state().params.brightness, 0.0);
      expect(state().refineHistory, isEmpty);
    });

    test('새 사진을 분석하면 다듬기 기록이 남지 않는다', () async {
      await analyze();
      await notifier().refine(photo, '밝게');
      analysisRepo.next = (f, t) async => _result('/saved/b.jpg');
      await notifier().analyzeAndTransform(File('/picked/b.jpg'));
      expect(state().refineUndo, isEmpty);
      expect(state().refineComment, isNull);
    });
  });
}
