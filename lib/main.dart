import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'hash_index.dart';
import 'home_page.dart';
import 'transfer_provider.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final prefs = await SharedPreferences.getInstance();
  final hashIndex = await _openHashIndex();

  runApp(
    ProviderScope(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(prefs),
        hashIndexProvider.overrideWithValue(hashIndex),
      ],
      child: const MyApp(),
    ),
  );
}

/// 找重複檔案的索引放在 App 自己的資料夾（macOS Application Support、Windows %APPDATA%）。
/// 打不開時改用記憶體裡的資料庫，只是下次要重算。
Future<HashIndex> _openHashIndex() async {
  try {
    final dir = await getApplicationSupportDirectory();
    await dir.create(recursive: true);
    return HashIndex.open(p.join(dir.path, 'hash_index.sqlite'));
  } catch (e) {
    debugPrint('無法開啟 hash 索引，改用暫存: $e');
    return HashIndex.inMemory();
  }
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: '照片檔案搬移工具',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(colorSchemeSeed: Colors.blue, useMaterial3: true),
      home: const HomePage(),
    );
  }
}
