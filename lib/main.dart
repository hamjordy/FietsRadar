import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'app.dart';
import 'services/shared_report_service.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const FietsRadarApp());
  unawaited(SharedReportService.initialize());
}
