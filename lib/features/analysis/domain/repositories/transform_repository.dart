import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../entities/transform_params.dart';

/// 사진 변형 저장소 인터페이스.
abstract class TransformRepository {
  /// 슬라이더 값으로 수동 변형
  Future<Map<String, dynamic>> applyManualTransform({
    File? imageFile,
    String? imageBase64,
    bool preview,
    required TransformParams params,
    Map<String, dynamic>? autoEdits,
    Map<String, dynamic>? regionParams,
    List<dynamic>? toneCurvePoints,
    CancelToken? cancelToken,
  });

  /// 보정 결과를 사용자 요청(말)으로 다듬을 값을 받는다. 그리지는 않는다.
  ///
  /// [resultImage]는 지금 화면의 결과 사진 — 모델이 보고 판단한다.
  Future<RefineResult> refine({
    required Uint8List resultImage,
    required TransformParams params,
    required String request,
    required String userId,
    List<String> history,
    bool reshapeEnabled,
    bool skinRetouchEnabled,
    CancelToken? cancelToken,
  });
}

/// 다듬기 응답. [params]는 고친 값을 합친 전체 값이다.
class RefineResult {
  final TransformParams params;
  final List<String> changed;
  final String? comment;
  final String? unsupported;

  const RefineResult({
    required this.params,
    this.changed = const [],
    this.comment,
    this.unsupported,
  });

  bool get hasChanges => changed.isNotEmpty;
}
