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
}
