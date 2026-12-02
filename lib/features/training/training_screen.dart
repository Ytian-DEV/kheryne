import 'dart:io';
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/config/app_config.dart';
import '../../core/data/ml_server_client.dart';
import '../../core/data/training_repository.dart';
import '../../core/layout/form_factor.dart';
import '../../core/models/models.dart';
import '../../core/models/serialization.dart';
import '../../core/providers.dart';
import '../../core/router/routes.dart';
import '../../core/theme/theme.dart';
import '../../core/utils/format.dart';
import '../../core/widgets/widgets.dart';
import '../auth/auth_controller.dart';
import 'batch_review_view.dart';
import 'genus_picker_sheet.dart';
import 'training_job_controller.dart';
import 'verified_genus_gallery_screen.dart';

const _labImageGroup = XTypeGroup(
  label: 'Microscope images',
  extensions: ['jpg', 'jpeg', 'png', 'webp', 'tif', 'tiff'],
);

enum _TrainingTab { labGroundTruth, reviewQueue, datasetBalance }

final mlHealthProvider = FutureProvider<MlServerHealth>(
  (ref) => ref.watch(mlServerClientProvider).checkHealth(),
);

final trainingSummaryProvider = FutureProvider<DatasetSummary>(
  (ref) => ref.watch(trainingRepositoryProvider).fetchSummary(),
);

final reviewQueueSamplesProvider = FutureProvider<List<TrainingSample>>(
  (ref) => ref.watch(trainingRepositoryProvider).listSamples(
        statuses: const [
          ReviewStatus.priorityReview,
          ReviewStatus.pendingReview,
          ReviewStatus.quarantinedQuality,
        ],
      ),
);

/// 2-Way Nematode Model Training & Curation Hub:
/// 1. Scientist / Owner Lab Ground-Truth Uploader & Box Annotator (`verified_gold`)
/// 2. Scientist Verification Queue for User-Submitted Scans (`verified_silver`)
/// 3. Dataset Balance & YOLO / Classifier Export Guide
class TrainingScreen extends ConsumerStatefulWidget {
  const TrainingScreen({super.key, this.embedded = false});
  final bool embedded;

  @override
  ConsumerState<TrainingScreen> createState() => _TrainingScreenState();
}

class _TrainingScreenState extends ConsumerState<TrainingScreen> {
  _TrainingTab _tab = _TrainingTab.labGroundTruth;

  @override
  Widget build(BuildContext context) {
    final auth = ref.watch(authProvider);
    final isCurator = auth.isScientistOrOwner;

    if (AppConfig.supabaseReady && !auth.isSignedIn) {
      return LargeTitleScaffold(
        title: 'Lab dataset',
        showBack: !widget.embedded,
        maxContentWidth: 860,
        slivers: [
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.only(top: KSpace.s32),
              child: EmptyState(
                art: LineArt.microscope,
                message: 'Sign in to manage training samples and review user scans.',
                detail: 'Owner and Scientist accounts can annotate gold ground-truth slides and verify user submissions.',
                action: 'Sign in',
                onAction: () => context.pushTo(Routes.auth),
              ),
            ),
          ),
        ],
      );
    }

    return LargeTitleScaffold(
      title: 'Lab dataset & review queue',
      showBack: !widget.embedded,
      maxContentWidth: 920,
      header: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          KSegmentedControl<_TrainingTab>(
            segments: [
              (_TrainingTab.labGroundTruth, isCurator ? 'Lab ground truth' : 'Submit slide', KIcons.flask),
              (_TrainingTab.reviewQueue, isCurator ? 'Review queue' : 'My submissions', KIcons.checkCircle),
              (_TrainingTab.datasetBalance, 'Dataset stats', KIcons.table),
            ],
            value: _tab,
            onChanged: (t) => setState(() => _tab = t),
          ),
        ],
      ),
      slivers: [
        SliverToBoxAdapter(
          child: switch (_tab) {
            _TrainingTab.labGroundTruth => _LabSampleComposer(isCurator: isCurator),
            _TrainingTab.reviewQueue => _ReviewQueueView(isCurator: isCurator),
            _TrainingTab.datasetBalance => const _DatasetBalanceView(),
          },
        ),
        const SliverToBoxAdapter(child: SizedBox(height: 96)),
      ],
    );
  }
}

class _LabSampleComposer extends ConsumerStatefulWidget {
  const _LabSampleComposer({required this.isCurator});
  final bool isCurator;

  @override
  ConsumerState<_LabSampleComposer> createState() => _LabSampleComposerState();
}

class _LabSampleComposerState extends ConsumerState<_LabSampleComposer> {
  Uint8List? _bytes;
  String? _fileName;
  Specimen? _tempSpecimen;
  List<Detection> _boxes = const [];
  String? _selectedBoxId;
  CanvasTool _tool = CanvasTool.draw;
  String _genus = 'Meloidogyne';
  int _objective = 40;
  String _lifeStage = 'adult_female';
  final _crop = TextEditingController();
  final _sampleCode = TextEditingController();
  final _locality = TextEditingController();
  final _notes = TextEditingController();
  bool _detecting = false;
  bool _submitting = false;
  bool _bulkImporting = false;
  bool _cancelBulk = false;
  int _bulkDone = 0;
  int _bulkTotal = 0;
  String? _bulkCurrentGenus;

  @override
  void dispose() {
    _crop.dispose();
    _sampleCode.dispose();
    _locality.dispose();
    _notes.dispose();
    super.dispose();
  }

  Future<void> _pickSlide() async {
    final file = await openFile(acceptedTypeGroups: const [_labImageGroup]);
    if (file == null) return;
    final bytes = await file.readAsBytes();
    final cache = ref.read(localCacheProvider);
    final tempId = newUuid();
    final savedPath = await cache.persistImageBytes(tempId, file.name, bytes);
    final inferred = inferGenusFromFileName(
      file.name,
      ref.read(referenceRepositoryProvider).allGenera,
    );

    setState(() {
      _bytes = bytes;
      _fileName = file.name;
      if (inferred != null) _genus = inferred;
      _detecting = true;
      _tempSpecimen = Specimen(
        id: tempId,
        seed: 1,
        fileName: file.name,
        objective: _objective,
        worms: const [],
        capturedAt: DateTime.now(),
        localPath: savedPath,
      );
      _boxes = const [];
      _selectedBoxId = null;
    });

    // Run OpenCV / ONNX candidate pre-detection if server is online so scientist can refine boxes quickly.
    if (ref.read(onlineProvider)) {
      final mlRes = await ref.read(mlServerClientProvider).detect(imageBytes: bytes, fileName: file.name);
      if (mounted && mlRes != null && mlRes.detections.isNotEmpty) {
        setState(() {
          _boxes = [
            for (final d in mlRes.detections) d.copyWith(kind: BoxKind.confirmed),
          ];
          _selectedBoxId = _boxes.first.id;
          _tool = CanvasTool.select;
        });
      }
    }
    if (mounted) setState(() => _detecting = false);
  }

  void _addBox(Rect r) {
    final d = Detection(id: newUuid(), rect: r, kind: BoxKind.confirmed, confidence: 1.0);
    setState(() {
      _boxes = [..._boxes, d];
      _selectedBoxId = d.id;
      _tool = CanvasTool.select;
    });
  }

  void _toggleSelectedClass() {
    if (_selectedBoxId == null) return;
    setState(() {
      _boxes = [
        for (final b in _boxes)
          if (b.id == _selectedBoxId)
            b.copyWith(
              kind: b.kind == BoxKind.rejected ? BoxKind.confirmed : BoxKind.rejected,
              rejectReason: b.kind == BoxKind.rejected ? null : 'Debris (negative)',
            )
          else
            b,
      ];
    });
  }

  void _removeSelected() {
    if (_selectedBoxId == null) return;
    setState(() {
      _boxes = _boxes.where((b) => b.id != _selectedBoxId).toList();
      _selectedBoxId = _boxes.firstOrNull?.id;
    });
  }

  Future<void> _submit() async {
    final bytes = _bytes;
    final name = _fileName;
    final tempSpec = _tempSpecimen;
    if (bytes == null || name == null || tempSpec == null) {
      showToast(context, 'Choose a microscope slide image first.');
      return;
    }
    if (_boxes.isEmpty) {
      showToast(context, 'Draw at least one bounding box around the nematode on the slide.');
      return;
    }

    setState(() => _submitting = true);
    try {
      final repo = ref.read(trainingRepositoryProvider);
      if (widget.isCurator) {
        await repo.submitScientistLabSample(
          imageBytes: bytes,
          fileName: name,
          verifiedGenus: _genus,
          objective: _objective,
          lifeStage: _lifeStage,
          crop: _crop.text,
          sampleCode: _sampleCode.text,
          locality: _locality.text,
          notes: _notes.text,
          annotations: [
            for (final b in _boxes)
              TrainingAnnotation(
                id: b.id,
                rect: b.rect,
                classLabel: b.kind == BoxKind.rejected ? 'debris' : 'nematode',
                genusLabel: b.kind == BoxKind.rejected ? null : _genus,
                confidence: 1.0,
                isGroundTruth: true,
              ),
          ],
        );
      } else {
        await repo.submitUserDetectionSample(
          specimen: tempSpec.copyWith(objective: _objective),
          detections: _boxes,
          imageBytes: bytes,
        );
      }

      ref.invalidate(trainingSummaryProvider);
      ref.invalidate(reviewQueueSamplesProvider);
      if (!mounted) return;
      setState(() {
        _bytes = null;
        _fileName = null;
        _tempSpecimen = null;
        _boxes = const [];
        _selectedBoxId = null;
        _notes.clear();
      });
      showToast(
        context,
        widget.isCurator
            ? 'Saved verified Gold ground-truth sample for $_genus.'
            : 'Submitted slide to the Scientist Review Queue.',
      );
    } catch (e) {
      if (mounted) showToast(context, 'Could not save training sample: $e');
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  Future<void> _pickGenus() async {
    final repo = ref.read(referenceRepositoryProvider);
    final picked = await showGenusPickerSheet(
      context,
      title: 'Ground-truth genus',
      current: _genus,
      targetGenera: repo.targetGenera,
      allGenera: repo.allGenera,
    );
    if (picked != null) setState(() => _genus = picked);
  }

  Future<void> _stageAndReviewBatch({required bool folder}) async {
    final inputs = <BatchFileInput>[];
    const exts = {'.jpg', '.jpeg', '.png', '.webp', '.tif', '.tiff'};

    if (folder) {
      final dirPath = await getDirectoryPath(confirmButtonText: 'Import dataset folder');
      if (dirPath == null || dirPath.trim().isEmpty) return;
      final root = Directory(dirPath);
      if (!await root.exists()) return;

      final imageFiles = <File>[];
      await for (final entity in root.list(recursive: true, followLinks: false)) {
        if (entity is File) {
          final dot = entity.path.lastIndexOf('.');
          final ext = dot >= 0 ? entity.path.substring(dot).toLowerCase() : '';
          if (exts.contains(ext)) imageFiles.add(entity);
        }
      }
      imageFiles.sort((a, b) => a.path.compareTo(b.path));
      for (final imgFile in imageFiles) {
        final name = imgFile.uri.pathSegments.isNotEmpty
            ? imgFile.uri.pathSegments.last
            : imgFile.path.split(Platform.pathSeparator).last;
        final parentName = imgFile.parent.path != root.path
            ? imgFile.parent.path.split(Platform.pathSeparator).last
            : null;
        final dot = imgFile.path.lastIndexOf('.');
        final txtPath = dot >= 0 ? '${imgFile.path.substring(0, dot)}.txt' : '${imgFile.path}.txt';
        inputs.add((
          fileName: name,
          bytes: await imgFile.readAsBytes(),
          parentFolder: parentName,
          adjacentTxtPath: txtPath,
        ));
      }
    } else {
      final pickedFiles = await openFiles(acceptedTypeGroups: const [_labImageGroup]);
      if (pickedFiles.isEmpty) return;
      for (final f in pickedFiles) {
        final path = f.path;
        final dot = path.lastIndexOf('.');
        final txtPath = path.isNotEmpty
            ? (dot >= 0 ? '${path.substring(0, dot)}.txt' : '$path.txt')
            : null;
        inputs.add((
          fileName: f.name,
          bytes: await f.readAsBytes(),
          parentFolder: null,
          adjacentTxtPath: txtPath,
        ));
      }
    }

    if (inputs.isEmpty) {
      if (mounted) showToast(context, 'No microscope images found.');
      return;
    }

    setState(() {
      _bulkImporting = true;
      _cancelBulk = false;
      _bulkDone = 0;
      _bulkTotal = inputs.length;
      _bulkCurrentGenus = null;
    });

    try {
      final staged = await stageBatchFiles(
        files: inputs,
        allGenera: ref.read(referenceRepositoryProvider).allGenera,
        defaultGenus: _genus,
        objective: _objective,
        cache: ref.read(localCacheProvider),
        mlClient: ref.read(mlServerClientProvider),
        isOnline: ref.read(onlineProvider),
        isCancelled: () => _cancelBulk || !mounted,
        onProgress: (done, total, genus) {
          if (!mounted) return;
          setState(() {
            _bulkDone = done;
            _bulkTotal = total;
            _bulkCurrentGenus = genus;
          });
        },
      );

      if (!mounted) return;
      setState(() {
        _bulkImporting = false;
        _cancelBulk = false;
      });
      if (staged.isEmpty) return;

      await Navigator.of(context).push<List<Specimen>>(
        MaterialPageRoute<List<Specimen>>(
          builder: (_) => BatchImportReviewScreen(
            initialSlides: staged,
            lifeStage: _lifeStage,
          ),
        ),
      );
    } catch (e) {
      if (mounted) {
        showToast(context, 'Could not stage batch images: $e');
      }
    } finally {
      if (mounted) {
        setState(() {
          _bulkImporting = false;
          _cancelBulk = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final k = context.k;
    final t = context.t;
    final desktop = FormFactor.of(context).isDesktop;

    return Padding(
      padding: const EdgeInsets.only(top: KSpace.s16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          StatusBanner(
            title: widget.isCurator
                ? 'Source 1 · Scientist / Owner Lab Ground-Truth Mode'
                : 'Source 2 · Submit Slide for Scientist Verification',
            message: widget.isCurator
                ? 'Upload a microscope slide, draw tight bounding boxes around every nematode (and optional negative debris boxes), and assign the verified genus. Saved directly as Gold training data.'
                : 'Upload a slide and mark candidate nematodes so a VSU scientist can verify it for future model training.',
            tone: BannerTone.info,
            icon: KIcons.flask,
          ),
          const SizedBox(height: KSpace.s16),
          if (_bulkImporting) ...[
            KCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Wrap(
                          spacing: KSpace.s8,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Text('Staging $_bulkDone / $_bulkTotal slides (not saved yet)', style: t.headline),
                            if (_bulkCurrentGenus != null) GenusName(_bulkCurrentGenus!, style: t.calloutStrong),
                          ],
                        ),
                      ),
                      KButton.secondary(
                        label: 'Stop',
                        icon: KIcons.close,
                        size: KButtonSize.compact,
                        onPressed: () => setState(() => _cancelBulk = true),
                      ),
                    ],
                  ),
                  const SizedBox(height: KSpace.s12),
                  LinearProgressIndicator(
                    value: _bulkTotal > 0 ? _bulkDone / _bulkTotal : null,
                    color: k.primary,
                    backgroundColor: k.container,
                  ),
                ],
              ),
            ),
            const SizedBox(height: KSpace.s16),
          ],
          if (_tempSpecimen == null)
            KCard(
              padding: const EdgeInsets.all(KSpace.s32),
              child: Column(
                children: [
                  Icon(KIcons.fileUp, size: 38, color: k.primary),
                  const SizedBox(height: KSpace.s12),
                  Text('Select a slide or bulk-import a folder', style: t.title2),
                  const SizedBox(height: KSpace.s4),
                  Text(
                    'Single slide: draw exact nematode & negative debris boxes.\nBulk import (files or folder): runs local auto-detection & genus pre-labeling for scientist review before saving.',
                    style: t.caption,
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: KSpace.s20),
                  Wrap(
                    spacing: KSpace.s12,
                    runSpacing: KSpace.s8,
                    alignment: WrapAlignment.center,
                    children: [
                      KButton(
                        label: 'Choose slide image',
                        icon: KIcons.upload,
                        onPressed: _bulkImporting ? null : _pickSlide,
                      ),
                      KButton.secondary(
                        label: 'Import batch files',
                        icon: KIcons.images,
                        onPressed: _bulkImporting ? null : () => _stageAndReviewBatch(folder: false),
                      ),
                      KButton.secondary(
                        label: 'Bulk import folder',
                        icon: KIcons.folder,
                        onPressed: _bulkImporting ? null : () => _stageAndReviewBatch(folder: true),
                      ),
                    ],
                  ),
                ],
              ),
            )
          else ...[
            Row(
              children: [
                Expanded(child: Text('${_fileName ?? ''} · ${_boxes.length} box${_boxes.length == 1 ? '' : 'es'}', style: t.subhead)),
                KButton.tertiary(label: 'Change image', size: KButtonSize.compact, onPressed: _pickSlide),
              ],
            ),
            const SizedBox(height: KSpace.s8),
            ClipRRect(
              borderRadius: KRadius.sheetAll,
              child: SizedBox(
                height: desktop ? 440 : 340,
                child: ColoredBox(
                  color: k.canvas,
                  child: BoxCanvas(
                    specimen: _tempSpecimen!,
                    detections: _boxes,
                    selectedId: _selectedBoxId,
                    tool: _tool,
                    allowEditAllBoxes: true,
                    onSelect: (id) => setState(() => _selectedBoxId = id),
                    onCreate: _addBox,
                    onChange: (id, rect) => setState(() {
                      _boxes = [for (final b in _boxes) b.id == id ? b.copyWith(rect: rect) : b];
                    }),
                  ),
                ),
              ),
            ),
            const SizedBox(height: KSpace.s12),
            Wrap(
              spacing: KSpace.s8,
              runSpacing: KSpace.s8,
              children: [
                TraitChip(
                  label: 'Draw box',
                  selected: _tool == CanvasTool.draw,
                  onTap: () => setState(() => _tool = CanvasTool.draw),
                ),
                TraitChip(
                  label: 'Select / resize',
                  selected: _tool == CanvasTool.select,
                  onTap: () => setState(() => _tool = CanvasTool.select),
                ),
                if (_selectedBoxId != null) ...[
                  TraitChip(
                    label: _boxes.firstWhere((b) => b.id == _selectedBoxId).kind == BoxKind.rejected
                        ? 'Class: Negative debris'
                        : 'Class: Nematode',
                    selected: true,
                    onTap: _toggleSelectedClass,
                  ),
                  TraitChip(
                    label: 'Delete box',
                    selected: false,
                    onTap: _removeSelected,
                  ),
                ],
                if (_detecting) Text('Running OpenCV candidate pre-scan…', style: t.caption),
              ],
            ),
            const SizedBox(height: KSpace.s20),
            if (widget.isCurator) ...[
              KListSection(
                header: 'VERIFIED GROUND-TRUTH LABELS',
                children: [
                  KListRow(
                    title: 'Verified genus',
                    leading: KIcons.leaf,
                    trailing: GenusName(_genus, style: t.bodyStyle.copyWith(color: k.textSecondary)),
                    chevron: true,
                    onTap: _pickGenus,
                  ),
                ],
              ),
              const SizedBox(height: KSpace.s12),
              KSegmentedControl<String>(
                segments: const [
                  ('adult_female', 'Female', null),
                  ('juvenile_j2', 'J2', null),
                  ('adult_male', 'Male', null),
                  ('cyst', 'Cyst', null),
                ],
                value: _lifeStage,
                onChanged: (v) => setState(() => _lifeStage = v),
              ),
              const SizedBox(height: KSpace.s12),
            ],
            KSegmentedControl<int>(
              segments: const [(10, '10×', null), (40, '40×', null), (100, '100×', null)],
              value: _objective,
              onChanged: (v) => setState(() => _objective = v),
            ),
            const SizedBox(height: KSpace.s12),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _crop,
                    decoration: const InputDecoration(labelText: 'Host crop (optional)', prefixIcon: Icon(KIcons.plant, size: KSize.icon)),
                  ),
                ),
                const SizedBox(width: KSpace.s12),
                Expanded(
                  child: TextField(
                    controller: _locality,
                    decoration: const InputDecoration(labelText: 'Site / locality (optional)', prefixIcon: Icon(KIcons.globe, size: KSize.icon)),
                  ),
                ),
              ],
            ),
            const SizedBox(height: KSpace.s12),
            TextField(
              controller: _notes,
              minLines: 2,
              maxLines: 4,
              decoration: const InputDecoration(hintText: 'Preparation notes, fixation or morphological observations'),
            ),
            const SizedBox(height: KSpace.s16),
            KButton(
              label: widget.isCurator ? 'Save Gold ground-truth sample' : 'Submit slide for scientist review',
              icon: KIcons.checkCircle,
              expand: true,
              loading: _submitting,
              onPressed: _submitting ? null : _submit,
            ),
          ],
        ],
      ),
    );
  }
}

class _ReviewQueueView extends ConsumerWidget {
  const _ReviewQueueView({required this.isCurator});
  final bool isCurator;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final samples = ref.watch(reviewQueueSamplesProvider);
    final now = ref.watch(clockProvider)();

    return Padding(
      padding: const EdgeInsets.only(top: KSpace.s16),
      child: AsyncView<List<TrainingSample>>(
        value: samples,
        onRetry: () => ref.invalidate(reviewQueueSamplesProvider),
        loading: Column(
          children: List.generate(
            3,
            (_) => const Padding(
              padding: EdgeInsets.only(bottom: KSpace.s12),
              child: SkeletonBlock(height: 140, radius: KRadius.card),
            ),
          ),
        ),
        isEmpty: (l) => l.isEmpty,
        empty: EmptyState(
          art: LineArt.emptySlide,
          message: isCurator ? 'No user submissions waiting for review.' : 'You haven’t submitted any slides yet.',
          detail: isCurator
              ? 'Uncertain or user-submitted scans automatically appear here for verification before retraining.'
              : 'Saved identifications (when training contribution is enabled) appear here.',
        ),
        data: (list) => Column(
          children: [
            for (final s in list)
              Padding(
                padding: const EdgeInsets.only(bottom: KSpace.s12),
                child: _QueueSampleCard(sample: s, now: now, isCurator: isCurator),
              ),
          ],
        ),
      ),
    );
  }
}

class _QueueSampleCard extends ConsumerStatefulWidget {
  const _QueueSampleCard({required this.sample, required this.now, required this.isCurator});
  final TrainingSample sample;
  final DateTime now;
  final bool isCurator;

  @override
  ConsumerState<_QueueSampleCard> createState() => _QueueSampleCardState();
}

class _QueueSampleCardState extends ConsumerState<_QueueSampleCard> {
  late String _selectedGenus = widget.sample.aiPredictedGenus ?? 'Meloidogyne';
  bool _busy = false;

  Future<void> _pickGenus() async {
    final repo = ref.read(referenceRepositoryProvider);
    final picked = await showGenusPickerSheet(
      context,
      title: 'Assign verified genus',
      current: _selectedGenus,
      targetGenera: repo.targetGenera,
      allGenera: repo.allGenera,
    );
    if (picked != null) setState(() => _selectedGenus = picked);
  }

  Future<void> _decide(bool approve) async {
    setState(() => _busy = true);
    try {
      await ref.read(trainingRepositoryProvider).reviewSample(
            sampleId: widget.sample.id,
            approve: approve,
            verifiedGenus: approve ? _selectedGenus : null,
          );
      ref.invalidate(reviewQueueSamplesProvider);
      ref.invalidate(trainingSummaryProvider);
      if (mounted) {
        showToast(
          context,
          approve ? 'Verified as $_selectedGenus (Silver training set).' : 'Rejected sample from training set.',
        );
      }
    } catch (_) {
      if (mounted) showToast(context, 'Could not update review status.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.sample;
    final k = context.k;
    final t = context.t;

    return KCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              ClipRRect(
                borderRadius: KRadius.smAll,
                child: SizedBox.square(
                  dimension: 88,
                  child: s.imageUrl != null
                      ? Image.network(s.imageUrl!, fit: BoxFit.cover)
                      : ColoredBox(
                          color: k.container,
                          child: Icon(KIcons.image, color: k.primary),
                        ),
                ),
              ),
              const SizedBox(width: KSpace.s12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            s.fileName,
                            style: t.headline,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        StatusChip(
                          label: s.reviewStatus.label,
                          icon: s.reviewStatus == ReviewStatus.priorityReview ? KIcons.warning : KIcons.clock,
                          color: s.reviewStatus == ReviewStatus.priorityReview ? k.warning : k.textSecondary,
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '${s.objective}× objective · ${s.annotations.length} box${s.annotations.length == 1 ? '' : 'es'} · ${relative(s.createdAt, widget.now)}',
                      style: t.caption,
                    ),
                    if (s.aiPredictedGenus != null) ...[
                      const SizedBox(height: 6),
                      Row(
                        children: [
                          Text('Model guess: ', style: t.caption),
                          GenusName(s.aiPredictedGenus!, style: t.calloutStrong),
                          if (s.aiConfidence != null) ...[
                            const SizedBox(width: KSpace.s8),
                            ConfidencePill(s.aiConfidence!, compact: true),
                          ],
                        ],
                      ),
                    ],
                    if (s.keyDisagreed) ...[
                      const SizedBox(height: 4),
                      Text('Dichotomous key disagreed with AI prediction', style: t.micro.copyWith(color: k.warning)),
                    ],
                  ],
                ),
              ),
            ],
          ),
          if (widget.isCurator) ...[
            const SizedBox(height: KSpace.s12),
            Divider(height: 1, color: k.separator),
            const SizedBox(height: KSpace.s12),
            Row(
              children: [
                Expanded(
                  child: Wrap(
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: KSpace.s8,
                    runSpacing: KSpace.s4,
                    children: [
                      Text('Verified genus:', style: t.caption),
                      GenusName(_selectedGenus, style: t.calloutStrong),
                      KButton.secondary(
                        label: 'Change',
                        icon: KIcons.leaf,
                        size: KButtonSize.compact,
                        onPressed: _busy ? null : _pickGenus,
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: KSpace.s8),
                KButton(
                  label: 'Reject',
                  icon: KIcons.close,
                  variant: KButtonVariant.destructive,
                  size: KButtonSize.compact,
                  onPressed: _busy ? null : () => _decide(false),
                ),
                const SizedBox(width: KSpace.s8),
                KButton(
                  label: 'Verify Silver',
                  icon: KIcons.check,
                  size: KButtonSize.compact,
                  loading: _busy,
                  onPressed: _busy ? null : () => _decide(true),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _DatasetBalanceView extends ConsumerStatefulWidget {
  const _DatasetBalanceView();

  @override
  ConsumerState<_DatasetBalanceView> createState() => _DatasetBalanceViewState();
}

class _DatasetBalanceViewState extends ConsumerState<_DatasetBalanceView> {
  String? _localDatasetDir;

  @override
  void initState() {
    super.initState();
    Future.microtask(() {
      if (mounted) ref.read(trainingJobProvider.notifier).syncFromServer();
    });
  }

  Future<void> _pickLocalTrainingFolder() async {
    final dir = await getDirectoryPath(confirmButtonText: 'Use folder for training');
    if (dir != null && dir.trim().isNotEmpty) {
      setState(() => _localDatasetDir = dir.trim());
    }
  }

  Future<void> _runTraining() =>
      ref.read(trainingJobProvider.notifier).start(localDatasetDir: _localDatasetDir);

  @override
  Widget build(BuildContext context) {
    final summaryAsync = ref.watch(trainingSummaryProvider);
    final healthAsync = ref.watch(mlHealthProvider);
    final job = ref.watch(trainingJobProvider);
    final isCurator = ref.watch(authProvider).isScientistOrOwner;
    final genera = ref.watch(referenceRepositoryProvider).targetGenera;
    final t = context.t;
    final k = context.k;

    ref.listen<MlTrainStatus>(trainingJobProvider, (prev, next) {
      if (prev != null && prev.isRunning && next.isCompleted && next.result != null && mounted) {
        showToast(context, 'Trained & hot-reloaded AI model v${next.result!.modelVersion}!');
      }
    });

    return Padding(
      padding: const EdgeInsets.only(top: KSpace.s16),
      child: AsyncView<DatasetSummary>(
        value: summaryAsync,
        onRetry: () => ref.invalidate(trainingSummaryProvider),
        loading: const SkeletonBlock(height: 280, radius: KRadius.card),
        data: (summary) => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            KCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Icon(KIcons.cpu, color: k.primary, size: KSize.icon),
                      const SizedBox(width: KSpace.s8),
                      Expanded(child: Text('Centralized AI Brain (YOLOv8 + Classifier)', style: t.headline)),
                      KIconButton(
                        icon: KIcons.retry,
                        label: 'Refresh server status',
                        onPressed: () => ref.invalidate(mlHealthProvider),
                      ),
                    ],
                  ),
                  const SizedBox(height: KSpace.s8),
                  healthAsync.when(
                    loading: () => Text('Checking local/cloud ML server…', style: t.caption),
                    error: (_, _) => Text('ML server status unavailable', style: t.caption),
                    data: (h) => Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          h.reachable
                              ? 'Server online · Detector: ${h.detectorEngine.toUpperCase()} · Classifier: ${h.classifierEngine.toUpperCase()} · Version: ${h.modelVersion}'
                              : 'ML server offline · Start server/ on port 7860 to train or run live detections.',
                          style: t.caption.copyWith(color: h.classifierReady ? k.success : k.textSecondary),
                        ),
                        if (h.trainedGenera.isNotEmpty) ...[
                          const SizedBox(height: KSpace.s8),
                          Wrap(
                            spacing: KSpace.s8,
                            runSpacing: KSpace.s4,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              Text('Trained genera:', style: t.captionStrong),
                              for (final gName in h.trainedGenera) GenusName(gName, style: t.calloutStrong),
                            ],
                          ),
                        ],
                      ],
                    ),
                  ),
                  if (job.isRunning) ...[
                    const SizedBox(height: KSpace.s12),
                    _LiveTrainingProgressCard(job: job),
                  ],
                  if (job.isCompleted && job.result != null) ...[
                    const SizedBox(height: KSpace.s12),
                    StatusBanner(
                      title: 'Model v${job.result!.modelVersion} (${job.result!.trainingBackend}) trained & hot-reloaded',
                      message:
                          'Trained on ${job.result!.sampleCount} slides (${job.result!.cropCount} crops) · Validation accuracy: ${(job.result!.valAccuracy * 100).toStringAsFixed(1)}%${job.elapsedSeconds > 0 ? ' · ${_formatElapsedSeconds(job.elapsedSeconds)}' : ''}',
                      tone: BannerTone.success,
                    ),
                  ],
                  if (job.isFailed && job.error != null) ...[
                    const SizedBox(height: KSpace.s12),
                    StatusBanner(
                      title: 'Could not run training',
                      message: job.error,
                      tone: BannerTone.error,
                    ),
                  ],
                  if (isCurator) ...[
                    const SizedBox(height: KSpace.s16),
                    KListSection(
                      children: [
                        KListRow(
                          title: 'Local 1,000+ image folder (optional)',
                          subtitle: _localDatasetDir ??
                              'Pick a local <Folder>/<Genus>/*.jpg folder to train directly from disk without uploading 1-by-1',
                          leading: KIcons.folder,
                          trailing: _localDatasetDir != null
                              ? KIconButton(
                                  icon: KIcons.close,
                                  label: 'Clear folder',
                                  onPressed: () => setState(() => _localDatasetDir = null),
                                )
                              : null,
                          onTap: job.isRunning ? null : _pickLocalTrainingFolder,
                        ),
                      ],
                    ),
                    const SizedBox(height: KSpace.s12),
                    KButton(
                      label: job.isRunning
                          ? 'Training in background (${(job.progress * 100).round()}%)…'
                          : 'Train & Reload AI Model (${summary.totalVerified} cloud slides${_localDatasetDir != null ? ' + local folder' : ''})',
                      icon: KIcons.cpu,
                      expand: true,
                      loading: job.isRunning,
                      onPressed: (job.isRunning || (summary.totalVerified == 0 && _localDatasetDir == null))
                          ? null
                          : _runTraining,
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: KSpace.s24),
            KListSection(
              header: 'TRAINING PIPELINE SUMMARY',
              footer: 'Only Gold (Scientist lab samples) and Silver (Scientist-verified user scans) are exported for model training.',
              children: [
                KListRow(title: 'Gold · Scientist lab ground truth', leading: KIcons.flask, leadingColor: k.success, value: '${summary.goldCount}'),
                KListRow(title: 'Silver · Verified user scans', leading: KIcons.checkCircle, leadingColor: k.primary, value: '${summary.silverCount}'),
                KListRow(title: 'Priority active-learning queue', leading: KIcons.warning, leadingColor: k.warning, value: '${summary.priorityCount}'),
                KListRow(title: 'Pending standard review', leading: KIcons.clock, value: '${summary.pendingCount}'),
                KListRow(title: 'Quarantined (blurry / too dark)', leading: KIcons.xCircle, leadingColor: k.error, value: '${summary.quarantinedCount}'),
              ],
            ),
            const SizedBox(height: KSpace.s24),
            Text('VERIFIED SAMPLES PER GENUS (${genera.length} TARGET GENERA)', style: t.sectionHeader),
            const SizedBox(height: KSpace.s8),
            KListSection(
              children: [
                for (final g in genera)
                  KListRow(
                    title: g.name,
                    titleWidget: GenusName(g.name, style: t.bodyStyle),
                    subtitle: g.family,
                    value: '${summary.perGenusVerified[g.name] ?? 0} verified',
                    chevron: true,
                    onTap: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => VerifiedGenusGalleryScreen(genusName: g.name),
                      ),
                    ),
                  ),
              ],
            ),
            if (summary.perGenusVerified.keys.any((kName) => !genera.any((g) => g.name == kName))) ...[
              const SizedBox(height: KSpace.s24),
              Text('ADDITIONAL NEMYS GENERA IN DATASET', style: t.sectionHeader),
              const SizedBox(height: KSpace.s8),
              KListSection(
                children: [
                  for (final entry in summary.perGenusVerified.entries)
                    if (!genera.any((g) => g.name == entry.key))
                      KListRow(
                        title: entry.key,
                        titleWidget: GenusName(entry.key, style: t.bodyStyle),
                        value: '${entry.value} verified',
                        chevron: true,
                        onTap: () => Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (_) => VerifiedGenusGalleryScreen(genusName: entry.key),
                          ),
                        ),
                      ),
                ],
              ),
            ],
            const SizedBox(height: KSpace.s24),
            KCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Export YOLO + Classifier Dataset', style: t.headline),
                  const SizedBox(height: KSpace.s8),
                  Text(
                    'Run server/export_dataset.py with your Supabase URL and service key (or Scientist token) to export verified Gold & Silver samples into Ultralytics YOLO detection format and cropped genus classification folders:',
                    style: t.caption,
                  ),
                  const SizedBox(height: KSpace.s8),
                  SelectableText(
                    'python server/export_dataset.py --out server/dataset_out',
                    style: t.captionStrong.copyWith(fontFeatures: KType.tabular),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

String _formatElapsedSeconds(double seconds) {
  final total = seconds.round().clamp(0, 86400);
  final m = total ~/ 60;
  final s = total % 60;
  if (m == 0) return '${s}s';
  return '${m}m ${s.toString().padLeft(2, '0')}s';
}

class _LiveTrainingProgressCard extends StatelessWidget {
  const _LiveTrainingProgressCard({required this.job});
  final MlTrainStatus job;

  static const _stages = [
    ('downloading', 'Download'),
    ('preparing', 'Prepare'),
    ('detector', 'YOLOv8'),
    ('classifier', 'Classifier'),
    ('exporting', 'Export'),
  ];

  int _stageOrder(String s) {
    final idx = _stages.indexWhere((e) => e.$1 == s);
    return idx < 0 ? 0 : idx;
  }

  @override
  Widget build(BuildContext context) {
    final k = context.k;
    final t = context.t;
    final activeIdx = _stageOrder(job.stage);
    final pct = (job.progress * 100).round();

    return Container(
      padding: const EdgeInsets.all(KSpace.s12),
      decoration: BoxDecoration(
        color: k.background,
        borderRadius: KRadius.cardAll,
        border: Border.all(color: k.primary.withValues(alpha: 0.4)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(child: Text(job.stageLabel, style: t.subhead)),
              Text(
                '$pct% · ${_formatElapsedSeconds(job.elapsedSeconds)}',
                style: t.captionStrong.copyWith(fontFeatures: KType.tabular, color: k.primary),
              ),
            ],
          ),
          const SizedBox(height: KSpace.s8),
          ClipRRect(
            borderRadius: KRadius.pill,
            child: LinearProgressIndicator(
              value: job.progress.clamp(0.02, 1.0),
              minHeight: 6,
              color: k.primary,
              backgroundColor: k.container,
            ),
          ),
          const SizedBox(height: KSpace.s12),
          Wrap(
            spacing: KSpace.s12,
            runSpacing: KSpace.s4,
            children: [
              for (var i = 0; i < _stages.length; i++)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      i < activeIdx
                          ? KIcons.checkCircle
                          : (i == activeIdx ? KIcons.cpu : KIcons.pending),
                      size: 14,
                      color: i < activeIdx
                          ? k.success
                          : (i == activeIdx ? k.primary : k.textSecondary),
                    ),
                    const SizedBox(width: KSpace.s4),
                    Text(
                      _stages[i].$2,
                      style: t.micro.copyWith(
                        color: i <= activeIdx ? k.text : k.textSecondary,
                      ),
                    ),
                  ],
                ),
            ],
          ),
          const SizedBox(height: KSpace.s8),
          Text(
            job.detail ?? 'Training runs in the background — you can switch tabs safely.',
            style: t.caption,
          ),
        ],
      ),
    );
  }
}
