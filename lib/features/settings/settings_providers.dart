import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../data/settings/data_health_service.dart';
import '../../domain/rules/data_health_rules.dart';
import '../attachments/attachment_providers.dart';

export '../../app/providers.dart'
    show appSettingsProvider, appSettingsServiceProvider;

/// Service provider for ADR-012 Data Health Check & atomic repair.
final dataHealthServiceProvider = FutureProvider<DataHealthService>((
  ref,
) async {
  final db = await ref.watch(databaseProvider.future);
  final attSvc = await ref.watch(billAttachmentServiceProvider.future);
  return DataHealthService(db, attachmentService: attSvc);
});

/// On-demand ADR-012 Data Health Check report snapshot.
final dataHealthReportProvider = FutureProvider<DataHealthReport>((ref) async {
  final svc = await ref.watch(dataHealthServiceProvider.future);
  return svc.checkHealth();
});
