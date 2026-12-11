import 'dart:io';

import 'package:path/path.dart' as p;

import 'database.dart';
import 'stored_path.dart';

/// 이 기기에 남은 분석 기록(DB 행 + 원본·썸네일 파일)을 계정 단위로 정리한다.
///
/// 규칙:
/// - Instagram 연결 해제 = 데이터 삭제. 기기의 기록과 사진도 모두 지운다 ([deleteAll]).
/// - 연결하면 주인 없는 기록(연결 전에 만든 것)은 그 계정 것이 된다 ([claimUnowned]).
/// - 토큰 만료로 연결이 끊긴 뒤 **다른** 계정으로 연결하면 이전 계정의 기록을
///   지운다 ([deleteOwnedByOthers]). 같은 계정으로 다시 연결하면 그대로 둔다.
///
/// 사용자가 갤러리에 저장한 사진은 앱 밖에 있으므로 건드리지 않는다.
class LocalRecordsService {
  LocalRecordsService({
    required AppDatabase database,
    DocumentsDirResolver documentsDir = defaultDocumentsDir,
  })  : _database = database,
        _documentsDir = documentsDir;

  final AppDatabase _database;
  final DocumentsDirResolver _documentsDir;

  /// 분석 원본·썸네일을 두는 폴더 (문서 디렉터리 기준).
  static const photosDirName = 'photos';

  /// 모든 기록과 사진 파일을 지운다. 지운 기록 수를 돌려준다.
  Future<int> deleteAll() async {
    final docsDir = await _documentsDir();
    final records = await _database.getAllAnalyses();
    final deleted = await _database.deleteAllAnalyses();
    await _deleteFilesOf(records, docsDir);
    // 기록이 가리키지 않는 파일(취소·실패로 남은 것)까지 폴더째 비운다.
    await _deleteDirectory(p.join(docsDir, photosDirName));
    return deleted;
  }

  /// [ownerId]가 아닌 다른 계정의 기록과 파일을 지운다. 지운 기록 수를 돌려준다.
  Future<int> deleteOwnedByOthers(String ownerId) async {
    if (ownerId.isEmpty) return 0;
    final docsDir = await _documentsDir();
    final records = await _database.getAnalysesOwnedByOthers(ownerId);
    for (final record in records) {
      await _database.deleteAnalysis(record.id);
    }
    await _deleteFilesOf(records, docsDir);
    return records.length;
  }

  /// 주인 없는 기록을 [ownerId]의 것으로 돌린다. 바뀐 기록 수를 돌려준다.
  Future<int> claimUnowned(String ownerId) async {
    if (ownerId.isEmpty) return 0;
    return _database.claimUnownedAnalyses(ownerId);
  }

  Future<void> _deleteFilesOf(
      List<AnalysisRecord> records, String docsDir) async {
    for (final stored in records) {
      final record = resolveRecordPaths(stored, docsDir);
      await _deleteFile(record.imagePath);
      await _deleteFile(record.thumbnailPath);
    }
  }

  Future<void> _deleteFile(String? path) async {
    if (path == null || path.isEmpty) return;
    try {
      final file = File(path);
      if (await file.exists()) await file.delete();
    } on FileSystemException {
      // 파일 하나를 못 지웠다고 나머지 정리를 멈추지 않는다
    }
  }

  Future<void> _deleteDirectory(String path) async {
    try {
      final dir = Directory(path);
      if (await dir.exists()) await dir.delete(recursive: true);
    } on FileSystemException {
      // 위와 같다
    }
  }
}
