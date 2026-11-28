import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:iphone_img_transfer/main.dart';
import 'package:iphone_img_transfer/transfer_provider.dart';

void main() {
  testWidgets('App starts and shows the home page', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();

    await tester.pumpWidget(
      ProviderScope(
        overrides: [sharedPreferencesProvider.overrideWithValue(prefs)],
        child: const MyApp(),
      ),
    );
    await tester.pump();

    expect(find.textContaining('年/月'), findsOneWidget);
  });

  testWidgets('找重複檔案預設收合，展開狀態會記住', (tester) async {
    tester.view.physicalSize = const Size(1200, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();

    await tester.pumpWidget(
      ProviderScope(
        overrides: [sharedPreferencesProvider.overrideWithValue(prefs)],
        child: const MyApp(),
      ),
    );
    await tester.pump();

    expect(find.text('找重複檔案'), findsOneWidget);
    expect(find.text('開始掃描'), findsNothing);

    await tester.tap(find.text('找重複檔案'));
    await tester.pumpAndSettle();
    expect(find.text('開始掃描'), findsOneWidget);
    expect(prefs.getBool('duplicate_section_expanded'), isTrue);

    await tester.tap(find.byTooltip('收合區塊'));
    await tester.pumpAndSettle();
    expect(find.text('開始掃描'), findsNothing);
    expect(prefs.getBool('duplicate_section_expanded'), isFalse);
  });

  testWidgets('監控中：開始掃描停用並顯示原因', (tester) async {
    tester.view.physicalSize = const Size(1200, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({
      'duplicate_section_expanded': true,
    });
    final prefs = await SharedPreferences.getInstance();
    final container = ProviderContainer(
      overrides: [sharedPreferencesProvider.overrideWithValue(prefs)],
    );
    addTearDown(container.dispose);
    container.read(monitoringProvider.notifier).state = true;

    await tester.pumpWidget(
      UncontrolledProviderScope(container: container, child: const MyApp()),
    );
    await tester.pump();

    final button = tester.widget<OutlinedButton>(
      find.widgetWithText(OutlinedButton, '開始掃描'),
    );
    expect(button.onPressed, isNull);
    expect(find.textContaining('監控中時「開始掃描」不能按'), findsOneWidget);
  });
}
