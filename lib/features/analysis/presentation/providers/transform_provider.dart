import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:gal/gal.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart' as p;

import '../../../../core/network/api_exception.dart';
import '../../../auth/presentation/providers/auth_provider.dart';
import '../../../settings/presentation/providers/settings_provider.dart';
import '../../../../core/services/image_service.dart';
import '../../di/analysis_providers.dart';
import '../../domain/entities/analysis_job_progress.dart';
import '../../domain/entities/stored_transform.dart';
import '../../domain/repositories/analysis_repository.dart';
import '../../domain/entities/transform_params.dart';
import '../../../../core/services/analytics_service.dart';

// Re-export TransformParams so existing consumers still see it here
export '../../domain/entities/transform_params.dart';

/// 피부 보정(잡티 제거·피부 스무딩)을 뺀 값.
///
/// 전역 값과 영역별 얼굴 값(regionParams.face)을 모두 0으로 만든다.
/// 서버가 `skin_retouch_enabled: false` 분석에서 하는 것과 같다.
({TransformParams params, Map<String, dynamic>? regionParams})
    withoutSkinRetouch(
  TransformParams params,
  Map<String, dynamic>? regionParams,
) {
  Map<String, dynamic>? region = regionParams;
  final face = regionParams?['face'];
  if (face is Map) {
    region = {
      ...regionParams!,
      'face': {
        ...Map<String, dynamic>.from(face),
        'skin_smoothing': 0.0,
        'blemish_removal': 0.0,
      },
    };
  }
  return (
    params: params.copyWith(skinSmoothing: 0.0, blemishRemoval: 0.0),
    regionParams: region,
  );
}

/// 얼굴/체형 보정(얼굴 갸름·턱선·눈 확대·다리·어깨·허리)을 뺀 값.
///
/// 서버가 `reshape_enabled: false` 분석에서 하는 것과 같다.
TransformParams withoutReshape(TransformParams params) => params.copyWith(
      faceSlim: 0.0,
      jawSharpen: 0.0,
      eyeEnlarge: 0.0,
      legStretch: 0.0,
      shoulderWidth: 0.0,
      waistSlim: 0.0,
    );

enum TransformStatus {
  idle,
  loadingAutoTransform,
  ready,
  applyingManual,
  /// 결과 다듬기 요청을 AI가 읽는 중 (값을 받으면 applyingManual로 다시 그린다)
  refining,
  saving,
  error,
}

/// [TransformNotifier.applyManual]의 결과.
enum ManualApplyResult {
  /// 새 사진을 받아 화면에 반영했다.
  applied,

  /// 서버·네트워크 오류로 반영하지 못했다 (오류 문구를 띄움).
  failed,

  /// 그사이 새 요청·새 사진으로 넘어가 결과를 버렸다.
  superseded,
}

class TransformState {
  final TransformStatus status;
  final TransformParams params;
  final TransformParams? originalParams;
  final Uint8List? transformedImageBytes;
  final List<Uint8List>? referenceImages;
  final String? errorMessage;
  final String? cachedFullBase64;
  final String? cachedPreviewBase64;

  /// 서버가 계산한 "왜 이렇게 보정했는지" 한 문장.
  final String? paramsComment;

  /// 수평 보정·크롭 등 기하 편집. 저장 시 그대로 되돌려 보내야
  /// 저장본이 미리보기와 같아진다.
  final Map<String, dynamic>? autoEdits;

  /// 하늘/얼굴/배경 영역별 보정. 같은 이유로 보관한다.
  final Map<String, dynamic>? regionParams;

  /// 대표 사진에서 뽑은 톤 커브 제어점. 프리셋 이름으로 표현되지 않아
  /// 저장 시에도 그대로 되돌려 보내야 한다.
  final List<dynamic>? toneCurvePoints;

  /// 이 상태를 만든 분석에 넘긴 원본 파일 경로.
  final String? sourceImagePath;

  /// 분석 저장소가 앱 문서 폴더에 복사해 둔 경로 (히스토리 기록의 imagePath).
  /// 변형 화면은 이 둘 중 하나로 열리므로 둘 다 들고 있어야 같은 사진인지 안다.
  final String? savedImagePath;

  /// 이 결과가 저장된 분석 기록(DB 행) id. 다시 분석할 때 새 행을 만들지 않고
  /// 이 행을 갱신하는 데 쓴다.
  final int? recordId;

  /// 로딩이 AI 분석이 아니라 저장된 값으로 다시 그리는 중인지 (문구용).
  final bool restoring;

  /// AI 분석 진행 상황(서버 작업 단계·경과). 대기 화면 문구용 — 아직
  /// 서버가 알려 주지 않았으면 null.
  final AnalysisJobProgress? analysisProgress;

  /// 이번 분석에 쓴 보정 스타일 이름 (설정에서 직접 골랐을 때만).
  /// 자동이거나 기록에서 복원한 결과면 null.
  final String? appliedStyleName;

  /// 결과 다듬기로 바꾸기 전 값들 (되돌리기용, 오래된 순).
  final List<TransformParams> refineUndo;

  /// 반영된 다듬기 요청 (오래된 순, 최근 5개). "조금 더" 같은 요청의 맥락이다.
  final List<String> refineHistory;

  /// 마지막 다듬기에서 바꾼 것 한 문장 / 할 수 없었던 것 한 문장.
  final String? refineComment;
  final String? refineUnsupported;

  const TransformState({
    this.status = TransformStatus.idle,
    this.params = const TransformParams(),
    this.originalParams,
    this.transformedImageBytes,
    this.referenceImages,
    this.errorMessage,
    this.cachedFullBase64,
    this.cachedPreviewBase64,
    this.paramsComment,
    this.autoEdits,
    this.regionParams,
    this.toneCurvePoints,
    this.sourceImagePath,
    this.savedImagePath,
    this.recordId,
    this.restoring = false,
    this.analysisProgress,
    this.appliedStyleName,
    this.refineUndo = const [],
    this.refineHistory = const [],
    this.refineComment,
    this.refineUnsupported,
  });

  /// 서버가 남긴 크롭 제안(autoEdits.suggested_crop / suggested_ratio)이 있는지.
  ///
  /// 서버는 AI가 고른 크롭이 화면의 60% 이상을 남기면 자동으로 적용하고
  /// (단, 85%를 넘게 남기는 크롭은 의미가 없어 버린다), 그보다 많이 잘라내는
  /// 크롭은 적용하지 않고 이 제안으로만 돌려준다 — 구도를 크게 바꾸는 결정은
  /// 사용자에게 맡긴다.
  bool get hasCropSuggestion =>
      autoEdits?['suggested_crop'] is Map ||
      autoEdits?['suggested_ratio'] is String;

  /// 사용자가 '추천 구도로 자르기'를 켜 두었는지.
  bool get cropSuggestionApplied => autoEdits?['apply_suggested_crop'] == true;

  /// AI가 크롭(또는 비율)을 제안한 이유. 서버가 정리해 둔 한 줄 문장이다.
  String? get cropReason => _nonEmpty(autoEdits?['crop_reason']);

  /// 인스타그램이 받지 않는 비율이라 서버가 자동으로 맞췄을 때 그 이유.
  String? get ratioReason => _nonEmpty(autoEdits?['ratio_reason']);

  static String? _nonEmpty(Object? v) =>
      v is String && v.trim().isNotEmpty ? v.trim() : null;

  /// 이 상태(변형 결과)가 [imagePath] 사진의 것인지.
  ///
  /// provider가 전역이라, 다른 사진의 결과가 남아 있는 채로 변형 화면이
  /// 열리면 지금 사진의 Before 옆에 이전 사진의 After가 뜬다.
  ///
  /// 화면과 상태 모두 기록 id를 알면 id로 판별한다 (같은 기록이면 경로 표기가
  /// 달라도 같은 사진, 다른 기록이면 다른 사진). 어느 쪽이든 모르면 경로로 본다.
  bool belongsTo(String imagePath, {int? recordId}) {
    if (recordId != null && this.recordId != null) {
      return recordId == this.recordId;
    }
    return imagePath == sourceImagePath || imagePath == savedImagePath;
  }

  TransformState copyWith({
    TransformStatus? status,
    TransformParams? params,
    TransformParams? originalParams,
    Uint8List? transformedImageBytes,
    List<Uint8List>? referenceImages,
    String? errorMessage,
    String? cachedFullBase64,
    String? cachedPreviewBase64,
    String? paramsComment,
    Map<String, dynamic>? autoEdits,
    Map<String, dynamic>? regionParams,
    List<dynamic>? toneCurvePoints,
    String? sourceImagePath,
    String? savedImagePath,
    int? recordId,
    bool? restoring,
    AnalysisJobProgress? analysisProgress,
    String? appliedStyleName,
    List<TransformParams>? refineUndo,
    List<String>? refineHistory,
    // 빈 문자열을 넘기면 지운다 (copyWith는 null로 되돌릴 수 없다)
    String? refineComment,
    String? refineUnsupported,
    // true면 원본 전체 크기 base64를 내려놓는다
    bool dropFullCache = false,
  }) {
    String? note(String? next, String? prev) =>
        next == null ? prev : (next.isEmpty ? null : next);
    return TransformState(
      status: status ?? this.status,
      params: params ?? this.params,
      originalParams: originalParams ?? this.originalParams,
      transformedImageBytes: transformedImageBytes ?? this.transformedImageBytes,
      referenceImages: referenceImages ?? this.referenceImages,
      errorMessage: errorMessage,
      cachedFullBase64:
          dropFullCache ? null : (cachedFullBase64 ?? this.cachedFullBase64),
      cachedPreviewBase64: cachedPreviewBase64 ?? this.cachedPreviewBase64,
      paramsComment: paramsComment ?? this.paramsComment,
      autoEdits: autoEdits ?? this.autoEdits,
      regionParams: regionParams ?? this.regionParams,
      toneCurvePoints: toneCurvePoints ?? this.toneCurvePoints,
      sourceImagePath: sourceImagePath ?? this.sourceImagePath,
      savedImagePath: savedImagePath ?? this.savedImagePath,
      recordId: recordId ?? this.recordId,
      restoring: restoring ?? this.restoring,
      analysisProgress: analysisProgress ?? this.analysisProgress,
      appliedStyleName: appliedStyleName ?? this.appliedStyleName,
      refineUndo: refineUndo ?? this.refineUndo,
      refineHistory: refineHistory ?? this.refineHistory,
      refineComment: note(refineComment, this.refineComment),
      refineUnsupported: note(refineUnsupported, this.refineUnsupported),
    );
  }
}

class TransformNotifier extends Notifier<TransformState> {
  CancelToken? _manualCancelToken;
  CancelToken? _autoTransformCancelToken;
  CancelToken? _refineCancelToken;

  /// [TransformState.transformedImageBytes]가 서버의 최종 화질 렌더링인지.
  /// 미리보기(저해상도) 바이트면 저장 폴백으로 쓰면 안 된다.
  bool _bytesAreFullQuality = false;

  @override
  TransformState build() {
    // 계정이 바뀌거나 연결이 끊기면(로그아웃·토큰 만료) 이전 사용자의
    // 대표 사진·변형 결과를 들고 있지 않는다. provider가 전역이라 직접 비운다.
    ref.listen(
      instagramAuthProvider.select((a) => a.userId),
      (previous, next) {
        if (previous == next) return;
        _autoTransformCancelToken?.cancel('계정 변경');
        _autoTransformCancelToken = null;
        _manualCancelToken?.cancel('계정 변경');
        _manualCancelToken = null;
        _refineCancelToken?.cancel('계정 변경');
        _refineCancelToken = null;
        _bytesAreFullQuality = false;
        state = const TransformState();
      },
    );
    return const TransformState();
  }

  /// 진행 중인 자동 변형 요청을 취소한다.
  ///
  /// 상태도 idle로 되돌린다. provider가 전역(non-autoDispose)이라
  /// loadingAutoTransform이 남으면 다음 화면이 "분석 중"으로 오인한다.
  void cancelAutoTransform() {
    _autoTransformCancelToken?.cancel('사용자 취소');
    _autoTransformCancelToken = null;
    if (state.status == TransformStatus.loadingAutoTransform) {
      state = TransformState(referenceImages: state.referenceImages);
    }
  }

  /// [token]의 요청이 아직 유효한지 — 취소됐거나 새 요청에 밀렸으면 false.
  bool _isCurrent(CancelToken token) =>
      !token.isCancelled && identical(token, _autoTransformCancelToken);

  /// 변형 화면을 나갈 때 원본 전체 크기 base64(수 MB)를 내려놓는다.
  ///
  /// provider가 전역이라 그대로 두면 다음 사진을 열 때까지 메모리에 남는다.
  /// 결과 사진과 미리보기용 작은 사본은 남겨, 같은 사진으로 돌아오면 다시
  /// 그리지 않고 슬라이더도 그대로 빠르다. 전체 크기 사본이 다시 필요하면
  /// (저장·얼굴/체형 보정) 원본 파일에서 같은 방법으로 다시 만든다.
  void releaseSourceCache() {
    if (state.cachedFullBase64 == null) return;
    state = state.copyWith(
      dropFullCache: true,
      errorMessage: state.errorMessage,
    );
  }

  void updateParamsOnly(TransformParams params) {
    state = state.copyWith(params: params);
  }

  /// 사용자 대표 사진을 받아 둔다. 이미 받아 두었으면 [force]가 아닐 때
  /// 다시 받지 않는다 (스타일 분석이 끝나면 대표 사진이 바뀌므로 force).
  Future<void> loadReferenceImages({bool force = false}) async {
    try {
      String userId = '';
      try {
        final authState = ref.read(instagramAuthProvider);
        userId = authState.userId ?? '';
      } catch (_) {}

      if (userId.isEmpty) return;

      if (!force &&
          state.referenceImages != null &&
          state.referenceImages!.isNotEmpty) {
        return;
      }

      final repo = ref.read(analysisRepositoryDIProvider);
      final images = await repo.fetchReferenceImages(userId);
      // 받는 사이 계정이 바뀌었으면 이전 사용자의 사진을 넣지 않는다
      if (ref.read(instagramAuthProvider).userId != userId) return;

      if (images.isNotEmpty) {
        final decoded = images.map((b64) => base64Decode(b64)).toList();
        state = state.copyWith(referenceImages: decoded);
        developer.log('Loaded ${decoded.length} reference images',
            name: 'Transform');
      }
    } catch (e) {
      developer.log('loadReferenceImages failed: $e', name: 'Transform');
    }
  }

  /// AI 분석 + 변형을 돌린다 (~30-70초, 유료 호출).
  ///
  /// [recordId]가 있으면 그 기록을 갱신하고, 없으면 새 기록을 만든다.
  Future<({String analysisJson, String imagePath, int recordId})?>
      analyzeAndTransform(File imageFile, {int? recordId}) async {
    // 이전 요청이 있으면 취소
    _autoTransformCancelToken?.cancel('새 자동 변형 요청');
    _refineCancelToken?.cancel('새 자동 변형 요청');
    // 이전 사진의 보정 적용 응답이 늦게 와서 새 사진 화면을 덮어쓰지 않게 한다.
    _manualCancelToken?.cancel('새 자동 변형 요청');
    _manualCancelToken = null;
    // 필드가 아니라 지역 변수로 잡는다. 이미지 처리 도중 취소되면 필드는
    // null이 되어, 그대로 넘기면 취소된 요청이 서버로 나가 버린다.
    final token = CancelToken();
    _autoTransformCancelToken = token;
    _bytesAreFullQuality = false;
    final analyticsTimer = Stopwatch()..start();
    var started = false; // analysis_start를 보냈는지 (아래 퍼널 주석 참고)

    // 새 사진을 시작할 때 이전 사진의 결과를 전부 비운다. copyWith는 null로
    // 되돌릴 수 없어 regionParams·톤 커브·보정 설명 등이 다음 사진에 새어 들었다.
    // 대표 사진은 사용자 단위라 유지한다.
    state = TransformState(
      status: TransformStatus.loadingAutoTransform,
      referenceImages: state.referenceImages,
      sourceImagePath: imageFile.path,
      recordId: recordId,
    );

    final imageService = ref.read(imageServiceProvider);
    // 압축본은 저장소에도 그대로 넘겨 같은 사진을 두 번 압축하지 않는다.
    // 끝나면(성공·실패 모두) 임시 압축 파일을 지운다.
    ({File file, String base64})? fullProcessed;
    try {
      final repo = ref.read(analysisRepositoryDIProvider);

      String userId = '';
      try {
        final authState = ref.read(instagramAuthProvider);
        userId = authState.userId ?? '';
      } catch (_) {}

      // 분석 퍼널: analysis_start는 '사용자가 분석을 시작했다'는 뜻이라
      // 이미지 처리보다 먼저 보낸다. 그래야 이미지 처리 실패도 start+fail 짝으로
      // 남는다. 스타일 선택값이 start 매개변수라 스타일부터 정한다.
      // fail/success는 start를 보낸 실행에서만 보낸다(started). 새 요청에 밀렸거나
      // 취소된 실행은 fail을 남기지 않는다 — start만 남아 '이탈'로 집계된다.
      // 설정의 '보정 스타일'을 반영한 프로필 (자동이면 저장된 프로필 그대로)
      final style = await resolveRequestStyle(ref);
      final styleProfile = style.profile;
      if (!_isCurrent(token)) return null;
      final manualStyle = editStyleById(style.choice);
      AnalyticsService.instance.analysisStart(style: style.choice);
      started = true;

      fullProcessed = await imageService.processImage(imageFile);
      final previewBase64 = await imageService.processPreviewImage(imageFile);
      if (!_isCurrent(token)) return null;

      state = state.copyWith(
        cachedFullBase64: fullProcessed.base64,
        cachedPreviewBase64: previewBase64,
      );

      final reshapeEnabled = await _reshapeEnabled();
      final skinRetouchEnabled = await _skinRetouchEnabled();
      if (!_isCurrent(token)) return null;

      final result = await repo.analyzeAndTransformRecord(
        imageFile: imageFile,
        processedImage: fullProcessed,
        styleProfile: styleProfile,
        userId: userId,
        reshapeEnabled: reshapeEnabled,
        skinRetouchEnabled: skinRetouchEnabled,
        cancelToken: token,
        recordId: recordId,
        onProgress: (progress) {
          // 새 요청에 밀렸거나 이미 끝난 요청의 진행 알림은 버린다
          if (!_isCurrent(token) ||
              state.status != TransformStatus.loadingAutoTransform) {
            return;
          }
          state = state.copyWith(analysisProgress: progress);
        },
      );
      if (!_isCurrent(token)) return null;

      final imageB64 = result.fullResult['image_base64'] as String?;
      final paramsMap = result.fullResult['params'] as Map<String, dynamic>?;
      final comment = result.fullResult['params_comment'] as String?;
      final analysisMap =
          result.fullResult['analysis'] as Map<String, dynamic>?;

      if (imageB64 == null) {
        AnalyticsService.instance.analysisFail(
            reason: 'no_image', elapsed: analyticsTimer.elapsed);
        state = state.copyWith(
          status: TransformStatus.error,
          errorMessage: '변형된 이미지를 받지 못했습니다',
        );
        return null;
      }

      final aiParams = paramsMap != null
          ? TransformParams.fromJson(paramsMap)
          : const TransformParams();

      state = state.copyWith(
        status: TransformStatus.ready,
        params: aiParams,
        originalParams: aiParams,
        transformedImageBytes: base64Decode(imageB64),
        paramsComment: comment,
        autoEdits: analysisMap?['autoEdits'] as Map<String, dynamic>?,
        regionParams: analysisMap?['regionParams'] as Map<String, dynamic>?,
        toneCurvePoints: paramsMap?['tone_curve_points'] as List<dynamic>?,
        savedImagePath: result.imagePath,
        recordId: result.recordId,
        appliedStyleName: manualStyle?.name,
      );
      _bytesAreFullQuality = true;
      AnalyticsService.instance
          .analysisSuccess(elapsed: analyticsTimer.elapsed);

      return (
        analysisJson: result.analysisJson,
        imagePath: result.imagePath,
        recordId: result.recordId,
      );
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel) {
        developer.log('analyzeAndTransform cancelled (정상 취소)', name: 'Transform');
        return null;
      }
      developer.log('analyzeAndTransform failed: $e', name: 'Transform');
      // 새 요청에 밀린 이전 요청의 실패가 새 요청의 로딩 상태를 덮지 않게
      if (!_isCurrent(token)) return null;
      if (started) {
        AnalyticsService.instance.analysisFail(
          reason: e.response?.statusCode != null ? 'server' : 'network',
          elapsed: analyticsTimer.elapsed,
        );
      }
      state = state.copyWith(
        status: TransformStatus.error,
        errorMessage: ApiException.fromDio(e).userMessage,
      );
    } catch (e) {
      developer.log('analyzeAndTransform failed: $e', name: 'Transform');
      if (!_isCurrent(token)) return null;
      if (started) {
        AnalyticsService.instance.analysisFail(
          reason: e is ApiException ? 'server' : 'unknown',
          elapsed: analyticsTimer.elapsed,
        );
      }
      final msg = e is ApiException ? e.userMessage : '분석 중 오류가 발생했습니다. 다시 시도해 주세요';
      state = state.copyWith(
        status: TransformStatus.error,
        errorMessage: msg,
      );
    } finally {
      final processed = fullProcessed;
      if (processed != null) {
        await imageService.deleteTempFile(processed.file);
      }
    }
    return null;
  }

  /// 기록에서 변형 화면을 연다.
  ///
  /// 기록에 변형 재현 정보(transformJson)가 있으면 AI를 부르지 않고
  /// apply-transform 한 번으로 같은 결과를 다시 그린다 — 새 기록도 만들지
  /// 않는다. 없으면(v3 이전 기록) 분석을 다시 돌리되 그 기록을 갱신한다.
  Future<({String analysisJson, String imagePath, int recordId})?> openRecord(
    int recordId,
    File imageFile,
  ) async {
    _autoTransformCancelToken?.cancel('기록 열기');
    _refineCancelToken?.cancel('기록 열기');
    _manualCancelToken?.cancel('기록 열기');
    _manualCancelToken = null;
    final token = CancelToken();
    _autoTransformCancelToken = token;
    _bytesAreFullQuality = false;

    state = TransformState(
      status: TransformStatus.loadingAutoTransform,
      referenceImages: state.referenceImages,
      sourceImagePath: imageFile.path,
      recordId: recordId,
      restoring: true,
    );

    SavedAnalysis? saved;
    try {
      saved = await ref.read(analysisRepositoryDIProvider).loadRecord(recordId);
    } catch (e) {
      developer.log('loadRecord failed: $e', name: 'Transform');
    }
    if (!_isCurrent(token)) return null;

    final transform = saved?.transform;
    if (saved == null || transform == null) {
      // 재현 정보가 없는 옛 기록 — 한 번 분석해 그 기록에 채운다.
      // 기록이 지워졌으면(saved == null) 새 기록으로 남긴다.
      return analyzeAndTransform(imageFile, recordId: saved?.id);
    }

    final ok = await _restore(
      imageFile,
      transform,
      recordId: saved.id,
      savedImagePath: saved.imagePath,
      token: token,
    );
    if (!ok) return null;
    return (
      analysisJson: saved.analysisJson,
      imagePath: saved.imagePath,
      recordId: saved.id,
    );
  }

  /// 저장된 변형 값으로 상태를 채우고 최종 화질로 다시 그린다 (AI 호출 없음).
  Future<bool> _restore(
    File imageFile,
    StoredTransform transform, {
    required int recordId,
    required String savedImagePath,
    required CancelToken token,
  }) async {
    try {
      final imageService = ref.read(imageServiceProvider);
      final fullProcessed = await imageService.processImage(imageFile);
      // base64만 쓴다. 임시 압축 파일은 바로 지운다.
      await imageService.deleteTempFile(fullProcessed.file);
      final previewBase64 = await imageService.processPreviewImage(imageFile);
      if (!_isCurrent(token)) return false;

      // 설정에서 얼굴/체형 보정·피부 보정을 끈 것이 확인되면 저장된 값을 쓰지
      // 않는다 (분석 당시 켜져 있었을 수 있다. 서버도 꺼져 있으면 0으로 계산한다).
      final applied = await _applyRetouchSettings(
          transform.transformParams, transform.regionParams);
      final params = applied.params;
      final regionParams = applied.regionParams;
      if (!_isCurrent(token)) return false;

      state = state.copyWith(
        cachedFullBase64: fullProcessed.base64,
        cachedPreviewBase64: previewBase64,
        params: params,
        originalParams: params,
        paramsComment: transform.paramsComment,
        autoEdits: transform.autoEdits,
        regionParams: regionParams,
        toneCurvePoints: transform.toneCurvePoints,
        savedImagePath: savedImagePath,
        recordId: recordId,
      );

      // 저장·공유와 같은 요청 — 화면의 After가 저장본과 같아진다.
      final result = await _renderFullQuality(imageFile, cancelToken: token);
      if (!_isCurrent(token)) return false;

      final imageB64 = result['image_base64'] as String?;
      if (imageB64 == null) {
        state = state.copyWith(
          status: TransformStatus.error,
          errorMessage: '변형된 이미지를 받지 못했습니다',
        );
        return false;
      }
      state = state.copyWith(
        status: TransformStatus.ready,
        transformedImageBytes: base64Decode(imageB64),
      );
      _bytesAreFullQuality = true;
      return true;
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel) return false;
      developer.log('restore failed: $e', name: 'Transform');
      if (!_isCurrent(token)) return false;
      state = state.copyWith(
        status: TransformStatus.error,
        errorMessage: '인터넷 연결을 확인해 주세요',
      );
    } catch (e) {
      developer.log('restore failed: $e', name: 'Transform');
      if (!_isCurrent(token)) return false;
      state = state.copyWith(
        status: TransformStatus.error,
        errorMessage: e is ApiException
            ? e.userMessage
            : '변형 결과를 불러오지 못했어요. 다시 시도해 주세요',
      );
    }
    return false;
  }

  /// '추천 구도로 자르기'를 켜고 끈다.
  ///
  /// autoEdits에 `apply_suggested_crop`을 싣기만 하면 apply-transform이 제안된
  /// 크롭·비율을 적용한다. 같은 autoEdits가 미리보기·저장·기록 복원에 모두
  /// 쓰이므로, 기록의 재현 정보에도 남겨 다시 열었을 때 같은 구도가 나오게 한다.
  Future<void> toggleSuggestedCrop(File imageFile) async {
    if (!state.hasCropSuggestion) return;
    final autoEdits = {
      ...?state.autoEdits,
      'apply_suggested_crop': !state.cropSuggestionApplied,
    };
    state = state.copyWith(autoEdits: autoEdits);

    final recordId = state.recordId;
    if (recordId != null) {
      try {
        await ref
            .read(analysisRepositoryDIProvider)
            .updateStoredAutoEdits(recordId, autoEdits);
      } catch (e) {
        // 화면의 결과는 그대로 쓸 수 있다. 기록에만 반영되지 않는다.
        developer.log('updateStoredAutoEdits failed: $e', name: 'Transform');
      }
    }
    await applyManual(imageFile, state.params);
  }

  /// 보정 값을 서버에서 다시 그린다.
  ///
  /// [ManualApplyResult.superseded]는 그사이 새 요청·새 사진·기록 열기로 넘어가
  /// 결과를 버린 경우다 — 호출한 쪽은 상태를 건드리지 말아야 한다.
  Future<ManualApplyResult> applyManual(File imageFile, TransformParams params) async {
    _manualCancelToken?.cancel('새 슬라이더 요청으로 인한 이전 요청 취소');
    final cancelToken = CancelToken();
    _manualCancelToken = cancelToken;
    // 그사이 새 요청·새 사진·기록 열기가 시작됐으면 이 응답은 버린다.
    // (취소가 응답 도착과 엇갈리면 Dio가 취소 예외 없이 결과를 돌려줄 수 있다.)
    bool isStale() => !identical(cancelToken, _manualCancelToken);

    state = state.copyWith(
      status: TransformStatus.applyingManual,
      params: params,
      errorMessage: null,
    );

    try {
      final transformRepo = ref.read(transformRepositoryProvider);
      final applied = await _applyRetouchSettings(params, state.regionParams);
      if (isStale()) return ManualApplyResult.superseded;
      final sent = applied.params;

      // reshape이 활성화되면 고해상도로 전송 (랜드마크 검출 정확도)
      final needsReshape = sent.faceSlim >= 0.01 ||
          sent.jawSharpen >= 0.01 ||
          sent.eyeEnlarge >= 0.01 ||
          sent.legStretch >= 0.01 ||
          sent.shoulderWidth.abs() >= 0.01 ||
          sent.waistSlim >= 0.01;

      final String? base64;
      final bool usePreview;
      if (needsReshape) {
        base64 = state.cachedFullBase64;
        usePreview = false;
      } else {
        base64 = state.cachedPreviewBase64;
        usePreview = base64 != null;
      }

      // 기하·영역 보정과 톤 커브도 함께 보낸다. 빼면 슬라이더를 건드리는 순간
      // 미리보기가 원본에 슬라이더만 얹은 그림으로 되돌아간다 — 수평 보정과
      // 크롭이 풀리고 영역별 보정이 사라져, 저장본과 다른 것을 보게 된다.
      // (e44dee2가 저장 경로에서 고친 것과 같은 문제가 미리보기에 남아 있었다.
      //  비싼 잡티 제거·피부 스무딩은 서버가 preview 플래그로 걸러낸다.)
      final result = await transformRepo.applyManualTransform(
        imageFile: base64 == null ? imageFile : null,
        imageBase64: base64,
        preview: usePreview,
        params: sent,
        autoEdits: state.autoEdits,
        regionParams: applied.regionParams,
        toneCurvePoints: state.toneCurvePoints,
        cancelToken: cancelToken,
      );

      if (isStale()) return ManualApplyResult.superseded;
      final imageB64 = result['image_base64'] as String?;

      if (imageB64 == null) {
        state = state.copyWith(status: TransformStatus.ready);
        return ManualApplyResult.failed;
      }

      state = state.copyWith(
        status: TransformStatus.ready,
        transformedImageBytes: base64Decode(imageB64),
      );
      _bytesAreFullQuality = !usePreview;
      return ManualApplyResult.applied;
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel) {
        developer.log('applyManual cancelled (정상 취소)', name: 'Transform');
        return ManualApplyResult.superseded;
      }
      if (isStale()) return ManualApplyResult.superseded;
      developer.log('applyManual failed: $e', name: 'Transform');
      const msg = '변형 적용에 실패했습니다. 다시 시도해 주세요';
      state = state.copyWith(
        status: TransformStatus.ready,
        errorMessage: msg,
      );
      return ManualApplyResult.failed;
    } catch (e) {
      if (isStale()) return ManualApplyResult.superseded;
      developer.log('applyManual failed: $e', name: 'Transform');
      final msg = e is ApiException ? e.userMessage : '변형 적용에 실패했습니다. 다시 시도해 주세요';
      state = state.copyWith(
        status: TransformStatus.ready,
        errorMessage: msg,
      );
      return ManualApplyResult.failed;
    }
  }

  /// 결과가 마음에 들지 않을 때, 사용자가 말한 방향으로 보정을 다듬는다.
  ///
  /// AI가 지금 결과 사진과 요청을 보고 보정 값을 고치면, 그 값으로 원본에서
  /// 다시 그린다([applyManual]). 결과 위에 덧칠하지 않으므로 여러 번 고쳐도
  /// 화질이 떨어지지 않고, 저장·기록 복원도 같은 값으로 같은 사진을 만든다.
  /// 바꾼 값은 기록에도 남겨, 다시 열면 다듬은 결과가 나온다.
  Future<void> refine(File imageFile, String request) async {
    final text = request.trim();
    final bytes = state.transformedImageBytes;
    if (text.isEmpty || bytes == null || state.status != TransformStatus.ready) {
      return;
    }
    _refineCancelToken?.cancel('새 다듬기 요청');
    final token = CancelToken();
    _refineCancelToken = token;
    final before = state.params;
    final undoBefore = state.refineUndo;
    final historyBefore = state.refineHistory;

    state = state.copyWith(
      status: TransformStatus.refining,
      refineComment: '',
      refineUnsupported: '',
    );

    try {
      final userId = ref.read(instagramAuthProvider).userId ?? '';
      final reshapeEnabled = await _reshapeEnabled();
      final skinRetouchEnabled = await _skinRetouchEnabled();
      if (token.isCancelled) return;

      final result = await ref.read(transformRepositoryProvider).refine(
            resultImage: bytes,
            params: before,
            request: text,
            userId: userId,
            history: state.refineHistory,
            reshapeEnabled: reshapeEnabled,
            skinRetouchEnabled: skinRetouchEnabled,
            cancelToken: token,
          );
      // 기다리는 사이 다른 사진·새 분석으로 넘어갔으면 버린다
      if (token.isCancelled || !identical(token, _refineCancelToken)) return;

      if (!result.hasChanges) {
        AnalyticsService.instance.refine(result: 'unsupported');
        state = state.copyWith(
          status: TransformStatus.ready,
          refineUnsupported:
              result.unsupported ?? '이 요청은 보정으로 바꿀 수 있는 부분을 찾지 못했어요',
        );
        return;
      }

      final history = [...state.refineHistory, text];
      state = state.copyWith(
        status: TransformStatus.ready,
        refineUndo: [...state.refineUndo, before],
        refineHistory: history.length > 5
            ? history.sublist(history.length - 5)
            : history,
        refineComment: result.comment ?? '요청을 반영했어요',
        refineUnsupported: result.unsupported ?? '',
      );
      AnalyticsService.instance.refine(result: 'changed');
      final outcome = await applyManual(imageFile, result.params);
      if (outcome == ManualApplyResult.applied) {
        await _persistParams();
      } else if (outcome == ManualApplyResult.failed &&
          identical(token, _refineCancelToken) &&
          !token.isCancelled) {
        // 다시 그리지 못했으면 화면은 다듬기 전 사진 그대로다. 값·되돌리기·
        // 안내 문구도 다듬기 전으로 돌려, 저장본이 화면과 달라지지 않게 한다.
        // (기록에는 남기지 않는다. 오류 문구는 applyManual이 띄운 것을 유지.)
        state = state.copyWith(
          params: before,
          refineUndo: undoBefore,
          refineHistory: historyBefore,
          refineComment: '',
          errorMessage: state.errorMessage,
        );
      }
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel) return;
      developer.log('refine failed: $e', name: 'Transform');
      if (!identical(token, _refineCancelToken)) return;
      AnalyticsService.instance.refine(result: 'fail');
      state = state.copyWith(
        status: TransformStatus.ready,
        errorMessage: ApiException.fromDio(e).userMessage,
      );
    } catch (e) {
      developer.log('refine failed: $e', name: 'Transform');
      if (!identical(token, _refineCancelToken)) return;
      AnalyticsService.instance.refine(result: 'fail');
      state = state.copyWith(
        status: TransformStatus.ready,
        errorMessage: e is ApiException
            ? e.userMessage
            : '요청을 반영하지 못했어요. 다시 시도해 주세요',
      );
    }
  }

  /// 마지막 다듬기를 되돌린다 (AI 호출 없음).
  Future<void> undoRefine(File imageFile) async {
    if (state.refineUndo.isEmpty || state.status != TransformStatus.ready) {
      return;
    }
    final previous = state.refineUndo.last;
    final current = state.params;
    final undoBefore = state.refineUndo;
    final history = state.refineHistory;
    final commentBefore = state.refineComment;
    state = state.copyWith(
      refineUndo: state.refineUndo.sublist(0, state.refineUndo.length - 1),
      refineHistory:
          history.isEmpty ? history : history.sublist(0, history.length - 1),
      refineComment: '이전 결과로 되돌렸어요',
      refineUnsupported: '',
    );
    AnalyticsService.instance.refine(result: 'undo');
    final outcome = await applyManual(imageFile, previous);
    if (outcome == ManualApplyResult.applied) {
      await _persistParams();
    } else if (outcome == ManualApplyResult.failed) {
      // 되돌리지 못했으면 화면은 지금 결과 그대로이므로 상태도 되돌리기 전으로.
      state = state.copyWith(
        params: current,
        refineUndo: undoBefore,
        refineHistory: history,
        refineComment: commentBefore ?? '',
        errorMessage: state.errorMessage,
      );
    }
  }

  /// 지금 보정 값을 기록에 남긴다. 실패해도 화면의 결과는 그대로 쓸 수 있다.
  Future<void> _persistParams() async {
    final recordId = state.recordId;
    if (recordId == null) return;
    try {
      await ref.read(analysisRepositoryDIProvider).updateStoredParams(
        recordId,
        {
          ...state.params.toApiMap(),
          'tone_curve_points': ?state.toneCurvePoints,
        },
      );
    } catch (e) {
      developer.log('updateStoredParams failed: $e', name: 'Transform');
    }
  }

  /// 최종 화질로 변형 결과를 만든다 (저장·공유가 공유하는 경로).
  ///
  /// 원본에 현재 슬라이더 값 + 기하·영역 보정을 다시 태운다. 미리보기 바이트는
  /// 사용자가 슬라이더를 만졌을 때 최신이 아닐 수 있어 그대로 쓰지 않는다.
  ///
  /// 재렌더링이 실패하면, 화면의 After가 서버의 최종 화질 결과일 때만 그걸
  /// 대신 쓴다. 미리보기 해상도 바이트를 조용히 저장하지 않도록 그 외에는
  /// null을 돌려 호출부가 실패를 알리게 한다.
  Future<Uint8List?> renderForExport(File imageFile) async {
    try {
      final result = await _renderFullQuality(imageFile);
      final imageB64 = result['image_base64'] as String?;
      if (imageB64 != null) return base64Decode(imageB64);
      return _bytesAreFullQuality ? state.transformedImageBytes : null;
    } catch (e) {
      developer.log('renderForExport failed: $e', name: 'Transform');
      return _bytesAreFullQuality ? state.transformedImageBytes : null;
    }
  }

  /// 현재 상태 그대로 원본에 최종 화질 변형을 태우는 요청.
  /// 저장·공유([renderForExport])와 기록 복원([openRecord])이 함께 쓴다 —
  /// 둘이 다른 요청을 만들면 복원한 After와 저장본이 달라진다.
  ///
  /// 설정에서 피부 보정·얼굴/체형 보정을 끄면 그 값을 0으로 보낸다 —
  /// apply-transform은 받은 값을 그대로 쓰므로 앱이 직접 걸러야 한다.
  Future<Map<String, dynamic>> _renderFullQuality(
    File imageFile, {
    CancelToken? cancelToken,
  }) async {
    final transformRepo = ref.read(transformRepositoryProvider);
    final fullBase64 = state.cachedFullBase64;
    final applied = await _applyRetouchSettings(state.params, state.regionParams);
    return transformRepo.applyManualTransform(
      imageFile: fullBase64 == null ? imageFile : null,
      imageBase64: fullBase64,
      preview: false,
      params: applied.params,
      autoEdits: state.autoEdits,
      regionParams: applied.regionParams,
      toneCurvePoints: state.toneCurvePoints,
      cancelToken: cancelToken,
    );
  }

  /// '얼굴/체형 보정' 설정. 로드 전이면 기다려서 읽는다 (읽기 실패 시 꺼짐).
  Future<bool> _reshapeEnabled() async {
    try {
      return await ref.read(reshapeEnabledSettingProvider.future);
    } catch (e) {
      developer.log('reshape setting read failed: $e', name: 'Transform');
      return false;
    }
  }

  /// 설정의 '피부 보정' 값. 읽지 못하면 기본값(켜짐).
  Future<bool> _skinRetouchEnabled() async {
    try {
      return await ref.read(skinRetouchEnabledSettingProvider.future);
    } catch (e) {
      developer.log('skin retouch setting read failed: $e', name: 'Transform');
      return true;
    }
  }

  /// 설정에 맞춰 apply-transform에 보낼 값을 거른다.
  /// 피부 보정이 꺼져 있으면 피부 값을, 얼굴/체형 보정이 꺼져 있으면
  /// 체형 값을 0으로 만든다.
  Future<({TransformParams params, Map<String, dynamic>? regionParams})>
      _applyRetouchSettings(
    TransformParams params,
    Map<String, dynamic>? regionParams,
  ) async {
    var out = (params: params, regionParams: regionParams);
    if (!await _reshapeEnabled()) {
      out = (params: withoutReshape(out.params), regionParams: out.regionParams);
    }
    if (!await _skinRetouchEnabled()) {
      out = withoutSkinRetouch(out.params, out.regionParams);
    }
    return out;
  }

  Future<String?> saveTransformedImage(File imageFile) async {
    state = state.copyWith(status: TransformStatus.saving);

    try {
      final bytes = await renderForExport(imageFile);

      if (bytes == null) {
        state = state.copyWith(
          status: TransformStatus.ready,
          errorMessage: state.transformedImageBytes == null
              ? '저장할 이미지가 없습니다'
              : '저장용 이미지를 만들지 못했어요. 다시 시도해 주세요',
        );
        return null;
      }

      final tempDir = await getTemporaryDirectory();
      final savePath = p.join(
        tempDir.path,
        'transformed_${DateTime.now().millisecondsSinceEpoch}.jpg',
      );
      await File(savePath).writeAsBytes(bytes);
      await Gal.putImage(savePath, album: 'Gamdo');
      AnalyticsService.instance.photoSaved(source: 'single');
      // 갤러리 저장은 끝났다. 임시 파일 정리 실패를 저장 실패로 알리지 않는다.
      try {
        await File(savePath).delete();
      } catch (_) {}

      state = state.copyWith(
        status: TransformStatus.ready,
        transformedImageBytes: bytes,
      );
      _bytesAreFullQuality = true;
      developer.log('Saved transformed image to gallery (full resolution)', name: 'Transform');
      return savePath;
    } catch (e) {
      developer.log('saveTransformedImage failed: $e', name: 'Transform');
      final msg = e is ApiException ? e.userMessage : '저장에 실패했습니다. 다시 시도해 주세요';
      state = state.copyWith(
        status: TransformStatus.ready,
        errorMessage: msg,
      );
      return null;
    }
  }
}

final transformProvider =
    NotifierProvider<TransformNotifier, TransformState>(() {
  return TransformNotifier();
});
