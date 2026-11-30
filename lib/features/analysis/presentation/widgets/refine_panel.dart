import 'package:flutter/material.dart';

import '../../../../core/theme/app_typography.dart';
import '../../../../core/widgets/insta_ui.dart';

/// 결과가 마음에 들지 않을 때 원하는 방향을 말로 요청하는 칸.
///
/// 자주 쓰는 요청은 알약 한 번으로 보내고, 그 밖의 요청은 직접 적는다.
/// AI가 보정 값을 고쳐 원본에서 다시 그린다 — 되돌리기는 AI 없이 직전 값으로.
class RefinePanel extends StatefulWidget {
  /// 다른 작업(다시 그리기·저장 등) 중이라 요청을 받을 수 없는지.
  final bool busy;

  /// AI가 요청을 읽는 중인지 (진행 문구용).
  final bool refining;
  final bool canUndo;

  /// 마지막 요청에서 바꾼 것 / 할 수 없었던 것.
  final String? comment;
  final String? unsupported;

  /// 요청을 보낸다. 반영되면 true — 입력칸을 비운다.
  final Future<bool> Function(String request) onSubmit;
  final VoidCallback onUndo;

  const RefinePanel({
    super.key,
    required this.busy,
    required this.refining,
    required this.canUndo,
    required this.onSubmit,
    required this.onUndo,
    this.comment,
    this.unsupported,
  });

  /// 알약 이름 → 서버에 보낼 요청.
  static const quickRequests = {
    '더 밝게': '조금 더 밝게',
    '더 어둡게': '조금 더 어둡게',
    '더 따뜻하게': '조금 더 따뜻한 색감으로',
    '더 차갑게': '조금 더 차가운 색감으로',
    '더 선명하게': '조금 더 선명하고 또렷하게',
    '더 자연스럽게': '보정을 약하게, 원본에 가깝게 자연스럽게',
  };

  static const maxLength = 200;

  @override
  State<RefinePanel> createState() => _RefinePanelState();
}

class _RefinePanelState extends State<RefinePanel> {
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _send(String request, {bool fromField = false}) async {
    final text = request.trim();
    if (text.isEmpty || widget.busy) return;
    FocusScope.of(context).unfocus();
    final ok = await widget.onSubmit(text);
    if (ok && fromField && mounted) _controller.clear();
  }

  @override
  Widget build(BuildContext context) {
    final secondary = TextStyle(fontSize: 13, color: context.instaSecondary);

    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.auto_fix_high_outlined,
                  size: 16, color: context.instaSecondary),
              const SizedBox(width: 6),
              Expanded(
                child: Text('원하는 느낌이 아니라면 말해 주세요', style: secondary),
              ),
              if (widget.canUndo)
                InstaPill(
                  label: '되돌리기',
                  selected: false,
                  dense: true,
                  onTap: widget.busy ? () {} : widget.onUndo,
                ),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final e in RefinePanel.quickRequests.entries)
                InstaPill(
                  label: e.key,
                  selected: false,
                  dense: true,
                  onTap: () => _send(e.value),
                ),
            ],
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _controller,
            enabled: !widget.busy,
            style: AppTypography.input,
            maxLength: RefinePanel.maxLength,
            minLines: 1,
            maxLines: 3,
            textInputAction: TextInputAction.send,
            onSubmitted: (v) => _send(v, fromField: true),
            decoration: InputDecoration(
              hintText: '예: 하늘은 더 파랗게, 피부는 화사하게',
              counterText: '',
              suffixIcon: IconButton(
                tooltip: '보내기',
                icon: const Icon(Icons.arrow_upward_rounded),
                onPressed: widget.busy
                    ? null
                    : () => _send(_controller.text, fromField: true),
              ),
            ),
          ),
          if (widget.refining)
            _Note(
              leading: const SizedBox(
                width: 12,
                height: 12,
                child: CircularProgressIndicator(strokeWidth: 1.5),
              ),
              text: '요청을 반영하는 중...',
            )
          else ...[
            if (widget.comment != null)
              _Note(
                leading: Icon(Icons.check_circle_outline,
                    size: 14, color: context.instaSecondary),
                text: widget.comment!,
              ),
            if (widget.unsupported != null)
              _Note(
                leading: Icon(Icons.info_outline,
                    size: 14, color: context.instaSecondary),
                text: widget.unsupported!,
              ),
          ],
        ],
      ),
    );
  }
}

class _Note extends StatelessWidget {
  final Widget leading;
  final String text;

  const _Note({required this.leading, required this.text});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(padding: const EdgeInsets.only(top: 2), child: leading),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              text,
              style: TextStyle(fontSize: 13, color: context.instaSecondary),
            ),
          ),
        ],
      ),
    );
  }
}
