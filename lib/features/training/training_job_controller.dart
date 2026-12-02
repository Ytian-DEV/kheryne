import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/data/ml_server_client.dart';
import '../../core/providers.dart';
import 'training_screen.dart';

/// Holds live background ML training state and polls `/v1/train/status`
/// so navigating away from Dataset stats never interrupts training.
class TrainingJobController extends Notifier<MlTrainStatus> {
  Timer? _pollTimer;
  String? _appliedResultJobId;
  bool _disposed = false;

  @override
  MlTrainStatus build() {
    _disposed = false;
    ref.onDispose(() {
      _disposed = true;
      _pollTimer?.cancel();
      _pollTimer = null;
    });
    return MlTrainStatus.idle;
  }

  void _ensurePolling() {
    if (_disposed || _pollTimer?.isActive == true) return;
    _pollTimer = Timer.periodic(const Duration(seconds: 2), (_) => unawaited(_poll()));
  }

  void _stopPolling() {
    _pollTimer?.cancel();
    _pollTimer = null;
  }

  Future<void> syncFromServer() async {
    if (_disposed || !ref.mounted) return;
    final status = await ref.read(mlServerClientProvider).fetchTrainingStatus();
    if (_disposed || !ref.mounted || status == null) return;
    _applyStatus(status);
  }

  Future<void> start({String? localDatasetDir}) async {
    if (_disposed || !ref.mounted || state.isRunning) return;
    state = const MlTrainStatus(
      state: 'running',
      stage: 'downloading',
      stageLabel: 'Starting background training job…',
      detail: 'Connecting to ML server',
      progress: 0.02,
    );
    try {
      final status = await ref.read(mlServerClientProvider).startTrainingJob(
            localDatasetDir: localDatasetDir,
          );
      if (_disposed || !ref.mounted) return;
      _applyStatus(status);
    } catch (e) {
      if (_disposed || !ref.mounted) return;
      _stopPolling();
      state = MlTrainStatus(
        state: 'failed',
        stage: 'failed',
        stageLabel: 'Could not start training',
        error: e.toString(),
      );
    }
  }

  Future<void> _poll() async {
    if (_disposed || !ref.mounted) {
      _stopPolling();
      return;
    }
    final status = await ref.read(mlServerClientProvider).fetchTrainingStatus();
    if (_disposed || !ref.mounted || status == null) return;
    _applyStatus(status);
  }

  void _applyStatus(MlTrainStatus status) {
    state = status;
    if (status.isRunning) {
      _ensurePolling();
      return;
    }
    _stopPolling();
    if (status.isCompleted && status.result != null && status.jobId != _appliedResultJobId) {
      _appliedResultJobId = status.jobId;
      final res = status.result!;
      final now = ref.read(clockProvider)();
      ref.read(settingsProvider.notifier).update(
            (s) => s.copyWith(
              modelVersion: res.modelVersion,
              modelSizeMb: double.parse((res.detectorSizeMb + res.classifierSizeMb).toStringAsFixed(1)),
              lastModelCheckAt: now,
            ),
          );
      ref.invalidate(mlHealthProvider);
      ref.invalidate(trainingSummaryProvider);
    }
  }
}

final trainingJobProvider = NotifierProvider<TrainingJobController, MlTrainStatus>(
  TrainingJobController.new,
);
