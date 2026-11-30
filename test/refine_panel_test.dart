import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gamdo/features/analysis/presentation/widgets/refine_panel.dart';

void main() {
  late List<String> sent;
  late int undos;

  Widget panel({
    bool busy = false,
    bool refining = false,
    bool canUndo = false,
    String? comment,
    String? unsupported,
    bool accept = true,
  }) =>
      MaterialApp(
        home: Scaffold(
          body: RefinePanel(
            busy: busy,
            refining: refining,
            canUndo: canUndo,
            comment: comment,
            unsupported: unsupported,
            onSubmit: (r) async {
              sent.add(r);
              return accept;
            },
            onUndo: () => undos++,
          ),
        ),
      );

  setUp(() {
    sent = [];
    undos = 0;
  });

  testWidgets('알약은 정해 둔 요청 문장을 보낸다', (tester) async {
    await tester.pumpWidget(panel());
    await tester.tap(find.text('더 따뜻하게'));
    await tester.pump();
    expect(sent, ['조금 더 따뜻한 색감으로']);
  });

  testWidgets('직접 적은 요청은 반영되면 입력칸을 비운다', (tester) async {
    await tester.pumpWidget(panel());
    await tester.enterText(find.byType(TextField), '  하늘 더 파랗게 ');
    await tester.tap(find.byTooltip('보내기'));
    await tester.pumpAndSettle();
    expect(sent, ['하늘 더 파랗게']);
    expect(find.text('하늘 더 파랗게'), findsNothing);
  });

  testWidgets('반영되지 않으면 적은 요청을 남겨 둔다', (tester) async {
    await tester.pumpWidget(panel(accept: false));
    await tester.enterText(find.byType(TextField), '잘라줘');
    await tester.tap(find.byTooltip('보내기'));
    await tester.pumpAndSettle();
    expect(find.text('잘라줘'), findsOneWidget);
  });

  testWidgets('빈 요청과 작업 중 요청은 보내지 않는다', (tester) async {
    await tester.pumpWidget(panel());
    await tester.tap(find.byTooltip('보내기'));
    await tester.pumpWidget(panel(busy: true));
    await tester.tap(find.text('더 밝게'));
    await tester.pump();
    expect(sent, isEmpty);
  });

  testWidgets('되돌리기는 되돌릴 것이 있을 때만 보인다', (tester) async {
    await tester.pumpWidget(panel());
    expect(find.text('되돌리기'), findsNothing);
    await tester.pumpWidget(panel(canUndo: true));
    await tester.tap(find.text('되돌리기'));
    expect(undos, 1);
  });

  testWidgets('진행 중에는 진행 문구를, 끝나면 바꾼 것과 못 한 것을 보여 준다', (tester) async {
    await tester.pumpWidget(panel(refining: true, comment: '이전 문구'));
    expect(find.text('요청을 반영하는 중...'), findsOneWidget);
    expect(find.text('이전 문구'), findsNothing);
    await tester.pumpWidget(
        panel(comment: '밝게 했어요', unsupported: '자르기는 할 수 없어요'));
    expect(find.text('밝게 했어요'), findsOneWidget);
    expect(find.text('자르기는 할 수 없어요'), findsOneWidget);
  });
}
