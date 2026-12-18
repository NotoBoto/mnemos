import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';

import 'lab_android.dart';
import 'lab_screen.dart';

/// Mnemos Lab (plan/STAGE_01.md): `--lab-run=<ids>`, `--lab-param=k=v`,
/// `--lab-exit`; on Android the same arguments come in the intent extra
/// `lab_args`.
Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  MediaKit.ensureInitialized();
  final lab = LabArgs(['--lab', ...args, ...await androidLabArgs()]);
  runApp(
    MaterialApp(
      title: 'Mnemos Lab',
      theme: ThemeData(brightness: Brightness.dark),
      home: LabScreen(args: lab),
    ),
  );
}
