import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';

import 'core/app_state.dart';
import 'ui/home_page.dart';

late final AppState app;

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // The macOS build is not sandboxed (it shares real folders), so skip
  // file_picker's sandbox entitlement check.
  if (Platform.isMacOS) await FilePicker.skipEntitlementsChecks();
  app = await AppState.create();
  runApp(const LocalFilesApp());
}

class LocalFilesApp extends StatelessWidget {
  const LocalFilesApp({super.key});

  @override
  Widget build(BuildContext context) {
    const seed = Color(0xFF2563EB);
    return MaterialApp(
      title: 'LocalFiles',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(colorSchemeSeed: seed, useMaterial3: true),
      darkTheme: ThemeData(colorSchemeSeed: seed, brightness: Brightness.dark, useMaterial3: true),
      home: const HomePage(),
    );
  }
}
