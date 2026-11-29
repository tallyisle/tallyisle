import 'dart:async';

import 'package:drift/drift.dart';

import '../../core/failure.dart';
import 'seed.dart';

part 'tables.dart';
part 'database.g.dart';

typedef DatabaseReplaceEvent = ({int generation, bool isFullReplace});

class _WriteGenerationTracker {
  int value = 0;

  void bump() {
    value++;
  }
}

class _WriteTrackingInterceptor extends QueryInterceptor {
  _WriteTrackingInterceptor(this._tracker);

  final _WriteGenerationTracker _tracker;

  static final RegExp _writeKeywordPattern = RegExp(
    r'\b(?:INSERT|UPDATE|DELETE|REPLACE|ALTER|DROP|CREATE)\b',
    caseSensitive: false,
  );
  static final RegExp _targetTablePattern = RegExp(
    r'\b(?:INTO|UPDATE(?:\s+OR\s+[A-Z]+)?|FROM)\s+"?([a-z0-9_]+)"?',
    caseSensitive: false,
  );
  static const Set<String> _nonBusinessTables = <String>{
    'ti_preference',
    'ti_write_command',
    'sqlite_sequence',
  };

  static bool _isBusinessDirectWriteTable(String sql) {
    final matches = _targetTablePattern.allMatches(sql);
    if (matches.isEmpty) return true;
    for (final m in matches) {
      final table = (m.group(1) ?? '').toLowerCase();
      if (table.isNotEmpty && !_nonBusinessTables.contains(table)) {
        return true;
      }
    }
    return false;
  }

  static bool _isBusinessCustomOrReturningWrite(String sql) {
    final trimmed = sql.trimLeft();
    if (trimmed.isEmpty) return false;
    final upper = trimmed.toUpperCase();
    if (upper.startsWith('PRAGMA') || upper.startsWith('EXPLAIN')) {
      return false;
    }
    if (!_writeKeywordPattern.hasMatch(trimmed)) {
      return false;
    }
    return _isBusinessDirectWriteTable(trimmed);
  }

  @override
  Future<int> runInsert(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final track = _isBusinessDirectWriteTable(statement);
    try {
      return await executor.runInsert(statement, args);
    } finally {
      if (track) _tracker.bump();
    }
  }

  @override
  Future<int> runUpdate(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final track = _isBusinessDirectWriteTable(statement);
    try {
      return await executor.runUpdate(statement, args);
    } finally {
      if (track) _tracker.bump();
    }
  }

  @override
  Future<int> runDelete(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final track = _isBusinessDirectWriteTable(statement);
    try {
      return await executor.runDelete(statement, args);
    } finally {
      if (track) _tracker.bump();
    }
  }

  @override
  Future<void> runBatched(
    QueryExecutor executor,
    BatchedStatements statements,
  ) async {
    final track =
        statements.arguments.isNotEmpty &&
        statements.statements.any(_isBusinessCustomOrReturningWrite);
    try {
      await executor.runBatched(statements);
    } finally {
      if (track) _tracker.bump();
    }
  }

  @override
  Future<void> runCustom(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final track = _isBusinessCustomOrReturningWrite(statement);
    try {
      await executor.runCustom(statement, args);
    } finally {
      if (track) _tracker.bump();
    }
  }

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final track = _isBusinessCustomOrReturningWrite(statement);
    try {
      return await executor.runSelect(statement, args);
    } finally {
      if (track) _tracker.bump();
    }
  }
}

@DriftDatabase(
  tables: [
    AccountBooks,
    Assets,
    BankCards,
    Budgets,
    ImportPlatforms,
    Records,
    RecordCategories,
    Remarks,
    RecordTemplates,
    Wishes,
    RecordPeriods,
    ReminderEvents,
    Installments,
    Notes,
    Tags,
    TagRecords,
    MoneySavePlans,
    MoneySavePlanRecords,
    AssetBooks,
    StatStories,
    AutoMaps,
    Currencies,
    WriteCommands,
    Preferences,
  ],
)
class AppDatabase extends _$AppDatabase {
  factory AppDatabase(QueryExecutor executor, {int Function()? nowMs}) {
    final tracker = _WriteGenerationTracker();
    final interceptor = _WriteTrackingInterceptor(tracker);
    final QueryExecutor wrapped;
    if (executor is DatabaseConnection) {
      wrapped = ApplyInterceptorConnection(executor).interceptWith(interceptor);
    } else {
      wrapped = ApplyInterceptor(executor).interceptWith(interceptor);
    }
    return AppDatabase._internal(wrapped, tracker, nowMs: nowMs);
  }

  AppDatabase._internal(
    super.executor,
    this._writeTracker, {
    int Function()? nowMs,
  }) : hasCustomClock = nowMs != null,
       nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);

  final _WriteGenerationTracker _writeTracker;
  final bool hasCustomClock;
  final int Function() nowMs;

  int _databaseReplaceGeneration = 0;
  final StreamController<DatabaseReplaceEvent> _databaseReplacedController =
      StreamController<DatabaseReplaceEvent>.broadcast();
  bool _backupOrExternalWriteLocked = false;
  final List<void Function()> _backupOrExternalWriteWaiters =
      <void Function()>[];

  /// `true` while a `TallyBackupService` sync/restore or an external MCP write
  /// holds the database-level exclusive coordination lock.
  bool get isBackupOrExternalWriteInFlight => _backupOrExternalWriteLocked;

  /// Zone-neutral FIFO async mutex aligning `TallyBackupService` (cloud sync
  /// Pull, 3-way merge, `.tally` restore) with external MCP mutations so
  /// concurrent cloud sync / restore and MCP writes never drop bills or skew
  /// cached balances.
  Future<T> runBackupOrExternalWriteExclusive<T>(
    Future<T> Function() action, {
    Duration? waitTimeout,
  }) async {
    if (_backupOrExternalWriteLocked) {
      final turn = Completer<void>();
      var timedOut = false;
      void wake() {
        if (!turn.isCompleted) {
          turn.complete();
        }
      }

      _backupOrExternalWriteWaiters.add(wake);
      Timer? timer;
      if (waitTimeout != null) {
        timer = Timer(waitTimeout, () {
          if (turn.isCompleted) return;
          timedOut = true;
          _backupOrExternalWriteWaiters.remove(wake);
          turn.completeError(
            const Failure(FailureCode.conflict, '当前正在执行云同步或备份恢复，请稍后重试'),
          );
        });
      }
      try {
        await turn.future;
      } finally {
        timer?.cancel();
      }
      if (timedOut) {
        throw const Failure(FailureCode.conflict, '当前正在执行云同步或备份恢复，请稍后重试');
      }
    }

    _backupOrExternalWriteLocked = true;
    try {
      return await action();
    } finally {
      if (_backupOrExternalWriteWaiters.isNotEmpty) {
        final nextWake = _backupOrExternalWriteWaiters.removeAt(0);
        nextWake();
      } else {
        _backupOrExternalWriteLocked = false;
      }
    }
  }

  /// Monotonically increasing generation counter incremented whenever any of
  /// the 22 synced business tables is written (`P0-01`).
  int get writeGeneration => _writeTracker.value;

  /// Monotonically increasing generation counter incremented whenever local
  /// business tables are replaced by backup restore, sync pull, or 3-way merge
  /// (`P1-10`).
  int get databaseReplaceGeneration => _databaseReplaceGeneration;

  /// Broadcast stream emitting every post-restore / post-pull / post-merge
  /// database replacement event so root-level listeners always invalidate
  /// global caches even if a local page or sheet unmounted (`P1-10`).
  Stream<DatabaseReplaceEvent> watchDatabaseReplaced() =>
      _databaseReplacedController.stream;

  void notifyDatabaseReplaced({required bool isFullReplace}) {
    _databaseReplaceGeneration++;
    _writeTracker.bump();
    if (!_databaseReplacedController.isClosed) {
      _databaseReplacedController.add((
        generation: _databaseReplaceGeneration,
        isFullReplace: isFullReplace,
      ));
    }
  }

  @override
  void notifyUpdates(Set<TableUpdate> updates) {
    final hasBusinessUpdate = updates.any(
      (u) => !_WriteTrackingInterceptor._nonBusinessTables.contains(
        u.table.toLowerCase(),
      ),
    );
    if (hasBusinessUpdate) {
      _writeTracker.bump();
    }
    super.notifyUpdates(updates);
  }

  @override
  Future<void> close() async {
    await _databaseReplacedController.close();
    await super.close();
  }

  /// Schema lock policy (ADR-013): the 24 SQLite tables and column definitions
  /// are strictly frozen; never alter schema without explicit user approval and
  /// a complete compatibility migration plan.
  @override
  int get schemaVersion => 1;

  @override
  MigrationStrategy get migration => MigrationStrategy(
    onCreate: (m) async {
      await m.createAll();
      await seedDefaults(this, nowMs());
    },
    onUpgrade: (m, from, to) async {
      if (from > to) {
        throw const Failure(FailureCode.upgradeRequired, '数据库版本较新，请使用更新的应用');
      }
      throw const Failure(FailureCode.migrationFailed, '没有可用的数据库升级路径，原库已保留');
    },
  );
}
