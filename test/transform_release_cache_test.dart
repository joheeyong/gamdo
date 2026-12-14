// ignore_for_file: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gamdo/features/analysis/presentation/providers/transform_provider.dart';

void main() {
  test('화면을 나가면 원본 전체 크기 사본만 내려놓고 나머지는 그대로 둔다', () {
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final notifier = c.read(transformProvider.notifier);
    final bytes = Uint8List.fromList([1, 2, 3]);
    notifier.state = TransformState(
      status: TransformStatus.ready,
      transformedImageBytes: bytes,
      cachedFullBase64: 'FULL',
      cachedPreviewBase64: 'PREVIEW',
      sourceImagePath: '/a.jpg',
      recordId: 7,
      paramsComment: '설명',
    );

    notifier.releaseSourceCache();

    final s = c.read(transformProvider);
    expect(s.cachedFullBase64, isNull);
    expect(s.cachedPreviewBase64, 'PREVIEW');
    expect(s.transformedImageBytes, same(bytes));
    expect(s.status, TransformStatus.ready);
    expect(s.recordId, 7);
    expect(s.paramsComment, '설명');
    // 같은 사진으로 돌아오면 결과를 그대로 다시 쓴다
    expect(s.belongsTo('/a.jpg', recordId: 7), isTrue);
  });

  test('내려놓을 것이 없으면 상태를 건드리지 않는다', () {
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final before = c.read(transformProvider);
    c.read(transformProvider.notifier).releaseSourceCache();
    expect(c.read(transformProvider), same(before));
  });
}
