import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:developer' as developer;

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:gal/gal.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart' as p;

import '../../../../core/network/api_exception.dart';
import '../../../auth/presentation/providers/auth_provider.dart';
import '../../../settings/presentation/providers/settings_provider.dart';
import '../../di/analysis_providers.dart';
import '../../../../core/services/analytics_service.dart';

/// 결과 사진을 내려 둘 폴더의 부모 (테스트에서 바꿔 끼운다).
final batchResultBaseDirProvider =
    Provider<Future<Directory> Function()>((ref) => getTemporaryDirectory);

enum BatchStatus {
  idle,
  processing,
  reviewing,
  saving,
  done,
  error,
}

class BatchItemResult {
  final File originalFile;

  /// 변형 결과 (임시 폴더의 JPEG). 예전에는 모든 사진의 결과를 전체 화질
  /// 바이트로 메모리에 들고 있어, 장수가 많으면 오래된 기기에서 앱이 죽을 수
  /// 있었다. 파일로 내려 두고 화면에 보이는 것만 읽는다.
  final File? transformedFile;
  final Map<String, dynamic>? analysis;
  final String? errorMessage;

  const BatchItemResult({
    required this.originalFile,
    this.transformedFile,
    this.analysis,
    this.errorMessage,
  });

  bool get isSuccess => transformedFile != null;
}

class BatchTransformState {
  final List<File> imageFiles;
  final List<BatchItemResult> results;
  final int currentIndex;
  final int completedCount;
  final BatchStatus status;
  final String? errorMessage;

  const BatchTransformState({
    this.imageFiles = const [],
    this.results = const [],
    this.currentIndex = 0,
    this.completedCount = 0,
    this.status = BatchStatus.idle,
    this.errorMessage,
  });

  int get totalCount => imageFiles.length;

  BatchTransformState copyWith({
    List<File>? imageFiles,
    List<BatchItemResult>? results,
    int? currentIndex,
    int? completedCount,
    BatchStatus? status,
    String? errorMessage,
  }) {
    return BatchTransformState(
      imageFiles: imageFiles ?? this.imageFiles,
      results: results ?? this.results,
      currentIndex: currentIndex ?? this.currentIndex,
      completedCount: completedCount ?? this.completedCount,
      status: status ?? this.status,
      errorMessage: errorMessage,
    );
  }
}

class BatchTransformNotifier extends Notifier<BatchTransformState> {
  /// 한 번에 변형할 수 있는 사진 수. 한 장마다 AI 분석 한 번이 들어간다.
  static const maxPhotos = 10;

  static const _resultDirName = 'gamdo_batch';

  /// 실행 세대. reset()이나 새 startBatch()가 올리면, 이전 루프는 자기 세대가
  /// 아님을 보고 state 쓰기·다음 요청을 멈춘다.
  int _generation = 0;
  CancelToken? _cancelToken;

  @override
  BatchTransformState build() {
    ref.onDispose(_cancelRunning);
    return const BatchTransformState();
  }

  void _cancelRunning() {
    _generation++;
    _cancelToken?.cancel('batch cancelled');
    _cancelToken = null;
    // 이전 배치의 결과 파일은 더 볼 일이 없다
    try {
      unawaited(_deleteFiles([
        for (final r in state.results)
          if (r.transformedFile != null) r.transformedFile!,
      ]));
    } catch (_) {
      // provider가 정리되는 중이라 상태를 읽을 수 없다 — 다음 배치가
      // 시작할 때 폴더째 지운다.
    }
  }

  static Future<void> _deleteFiles(List<File> files) async {
    for (final f in files) {
      try {
        if (await f.exists()) await f.delete();
      } catch (_) {
        // 임시 파일 정리 실패는 무시
      }
    }
  }

  /// 결과 폴더를 준비한다. 앱이 중간에 죽어 남은 예전 결과는 여기서 지운다.
  Future<Directory> _prepareResultDir() async {
    final base = await ref.read(batchResultBaseDirProvider)();
    final dir = Directory(p.join(base.path, _resultDirName));
    try {
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {}
    return dir.create(recursive: true);
  }

  /// 배치 처리 시작: 여러 장의 사진을 순차적으로 분석+변형
  Future<void> startBatch(List<File> files) async {
    if (files.length > maxPhotos) files = files.sublist(0, maxPhotos);
    _cancelRunning();
    final generation = _generation;
    final cancelToken = CancelToken();
    _cancelToken = cancelToken;
    bool isStale() => generation != _generation || cancelToken.isCancelled;
    AnalyticsService.instance.batchStart(count: files.length);

    state = BatchTransformState(
      imageFiles: files,
      results: [],
      currentIndex: 0,
      completedCount: 0,
      status: BatchStatus.processing,
    );

    final repo = ref.read(analysisRepositoryDIProvider);

    String userId = '';
    try {
      final authState = ref.read(instagramAuthProvider);
      userId = authState.userId ?? '';
    } catch (_) {}

    // 설정의 '피부 보정' — 꺼 두었으면 서버가 잡티 제거·피부 스무딩을 뺀다.
    bool skinRetouchEnabled = true;
    try {
      skinRetouchEnabled =
          await ref.read(skinRetouchEnabledSettingProvider.future);
    } catch (_) {}
    // 설정의 '얼굴/체형 보정' — 예전에는 배치가 이 값을 넘기지 않아 항상 꺼짐이었다.
    bool reshapeEnabled = false;
    try {
      reshapeEnabled = await ref.read(reshapeEnabledSettingProvider.future);
    } catch (_) {}
    // 설정의 '보정 스타일'을 반영한 프로필 — 단건 분석과 같은 함수로 만든다.
    final styleProfile = await resolveRequestStyleProfile(ref);
    if (isStale()) return;

    // 폴더 준비는 첫 분석과 나란히 돌린다 (분석 시작을 늦추지 않는다).
    final Future<Directory?> resultDirReady =
        _prepareResultDir().then<Directory?>((d) => d).catchError((Object e) {
      developer.log('Batch result dir failed: $e', name: 'BatchTransform');
      return null;
    });

    final results = <BatchItemResult>[];

    for (int i = 0; i < files.length; i++) {
      if (isStale()) return;
      state = state.copyWith(currentIndex: i);

      try {
        final result = await repo.analyzeAndTransform(
          imageFile: files[i],
          styleProfile: styleProfile,
          userId: userId,
          reshapeEnabled: reshapeEnabled,
          skinRetouchEnabled: skinRetouchEnabled,
          cancelToken: cancelToken,
        );
        if (isStale()) return;

        final imageB64 = result.fullResult['image_base64'] as String?;
        final analysis = result.fullResult['analysis'] as Map<String, dynamic>?;

        if (imageB64 != null) {
          File? saved;
          final resultDir = await resultDirReady;
          if (resultDir != null) {
            try {
              saved = await File(
                p.join(resultDir.path, '${generation}_$i.jpg'),
              ).writeAsBytes(base64Decode(imageB64));
            } catch (e) {
              developer.log('Batch item $i write failed: $e',
                  name: 'BatchTransform');
            }
          }
          if (isStale()) {
            // 쓰는 사이 화면을 나갔다 — 방금 쓴 파일을 남기지 않는다
            if (saved != null) unawaited(_deleteFiles([saved]));
            return;
          }
          results.add(saved != null
              ? BatchItemResult(
                  originalFile: files[i],
                  transformedFile: saved,
                  analysis: analysis,
                )
              : BatchItemResult(
                  originalFile: files[i],
                  errorMessage: '결과 사진을 보관하지 못했습니다',
                ));
        } else {
          results.add(BatchItemResult(
            originalFile: files[i],
            errorMessage: '변형 이미지 없음',
          ));
        }
      } catch (e) {
        if (isStale()) return;
        developer.log('Batch item $i failed: $e', name: 'BatchTransform');
        final msg = e is ApiException ? e.userMessage : '분석에 실패했습니다';
        results.add(BatchItemResult(
          originalFile: files[i],
          errorMessage: msg,
        ));
      }

      state = state.copyWith(
        results: List.from(results),
        completedCount: results.length,
      );
    }

    if (isStale()) return;
    if (identical(_cancelToken, cancelToken)) _cancelToken = null;
    final successCount =
        results.where((r) => r.isSuccess).length;
    AnalyticsService.instance.batchComplete(
      successCount: successCount,
      failCount: results.length - successCount,
    );
    state = state.copyWith(
      status: BatchStatus.reviewing,
      currentIndex: 0,
    );
  }

  /// 현재 보고 있는 사진 인덱스 변경
  void setCurrentIndex(int index) {
    if (index >= 0 && index < state.results.length) {
      state = state.copyWith(currentIndex: index);
    }
  }

  /// 전체 저장
  ///
  /// 검토 중일 때만 저장한다. 저장이 끝난(done) 뒤 다시 누르면 같은 사진이
  /// 갤러리에 한 번 더 들어가므로 0을 돌려준다.
  Future<int> saveAll() async {
    if (state.status != BatchStatus.reviewing) return 0;
    final generation = _generation;
    state = state.copyWith(status: BatchStatus.saving);
    int savedCount = 0;

    try {
      for (int i = 0; i < state.results.length; i++) {
        final file = state.results[i].transformedFile;
        if (file == null) continue;

        try {
          await Gal.putImage(file.path, album: 'Gamdo');
          savedCount++;
          // 저장 중 화면을 나가 reset됐다면 남은 사진은 저장하지 않는다.
          if (generation != _generation) return savedCount;
        } catch (e) {
          developer.log('Failed to save batch item $i: $e',
              name: 'BatchTransform');
        }
      }

      if (generation != _generation) return savedCount;
      if (savedCount > 0) {
        AnalyticsService.instance
            .photoSaved(source: 'batch', count: savedCount);
      }
      state = state.copyWith(status: BatchStatus.done);
      developer.log('Batch save complete: $savedCount/${state.results.length}',
          name: 'BatchTransform');
    } catch (e) {
      if (generation != _generation) return savedCount;
      developer.log('Batch saveAll failed: $e', name: 'BatchTransform');
      final msg = e is ApiException ? e.userMessage : '저장에 실패했습니다. 다시 시도해 주세요';
      state = state.copyWith(
        status: BatchStatus.error,
        errorMessage: msg,
      );
    }

    return savedCount;
  }

  /// 상태 초기화. 진행 중인 배치가 있으면 요청을 취소하고 루프를 멈춘다.
  void reset() {
    _cancelRunning();
    state = const BatchTransformState();
  }
}

final batchTransformProvider =
    NotifierProvider<BatchTransformNotifier, BatchTransformState>(() {
  return BatchTransformNotifier();
});
