import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/data/local_cache_store.dart';
import '../../core/data/ml_server_client.dart';
import '../../core/data/training_repository.dart';
import '../../core/models/models.dart';
import '../../core/models/serialization.dart';
import '../../core/providers.dart';
import '../../core/theme/theme.dart';
import '../../core/widgets/widgets.dart';
import 'genus_picker_sheet.dart';
import 'training_screen.dart';

typedef BatchFileInput = ({
  String fileName,
  Uint8List bytes,
  String? parentFolder,
  String? adjacentTxtPath,
});

/// Stages local microscope files for Scientist Review **without** writing to Supabase.
Future<List<StagedBatchSlide>> stageBatchFiles({
  required List<BatchFileInput> files,
  required List<GenusInfo> allGenera,
  required String defaultGenus,
  required int objective,
  required LocalCacheStore cache,
  required MlServerClient mlClient,
  required bool isOnline,
  void Function(int done, int total, String? currentGenus)? onProgress,
  bool Function()? isCancelled,
}) async {
  await cache.init();
  final staged = <StagedBatchSlide>[];
  final total = files.length;

  for (var i = 0; i < total; i++) {
    if (isCancelled?.call() ?? false) break;
    final item = files[i];
    final slideId = newUuid();
    final localPath = await cache.persistImageBytes(slideId, item.fileName, item.bytes);

    var genus = (item.parentFolder != null ? inferGenusFromFileName(item.parentFolder!, allGenera) : null) ??
        inferGenusFromFileName(item.fileName, allGenera);
    final boxes = <Detection>[];

    // 1. Parse adjacent YOLO labels (<stem>.txt) if available on disk.
    final txtPath = item.adjacentTxtPath;
    if (txtPath != null) {
      final txtFile = File(txtPath);
      if (await txtFile.exists()) {
        final lines = await txtFile.readAsLines();
        for (final ln in lines) {
          final parts = ln.trim().split(RegExp(r'\s+'));
          if (parts.length >= 5) {
            final cls = int.tryParse(parts[0]) ?? 0;
            final cx = double.tryParse(parts[1]) ?? 0.5;
            final cy = double.tryParse(parts[2]) ?? 0.5;
            final bw = double.tryParse(parts[3]) ?? 0.6;
            final bh = double.tryParse(parts[4]) ?? 0.6;
            boxes.add(
              Detection(
                id: newUuid(),
                rect: Rect.fromLTRB(
                  (cx - bw / 2).clamp(0.0, 0.98),
                  (cy - bh / 2).clamp(0.0, 0.98),
                  (cx + bw / 2).clamp(0.02, 1.0),
                  (cy + bh / 2).clamp(0.02, 1.0),
                ),
                kind: cls == 0 ? BoxKind.confirmed : BoxKind.rejected,
                confidence: 1.0,
                rejectReason: cls == 0 ? null : 'Debris (negative)',
              ),
            );
          }
        }
      }
    }

    // 2. Otherwise run local/server automated detection into staging state only.
    if (boxes.isEmpty && isOnline) {
      final mlRes = await mlClient.detect(imageBytes: item.bytes, fileName: item.fileName);
      if (mlRes != null && mlRes.detections.isNotEmpty) {
        for (final d in mlRes.detections) {
          boxes.add(d.copyWith(kind: BoxKind.confirmed));
        }
      }
    }

    // 3. Initial automated genus pre-labeling if folder/filename did not specify it.
    double? aiConfidence;
    if (genus == null && isOnline && boxes.isNotEmpty) {
      try {
        final analyzeRes = await mlClient.analyze(
          imageBytes: item.bytes,
          fileName: item.fileName,
          rect: boxes.first.rect,
        );
        genus = analyzeRes.classification.genus.name;
        aiConfidence = analyzeRes.classification.genus.confidence;
      } catch (_) {}
    }

    final resolvedGenus = genus ?? defaultGenus;
    onProgress?.call(i + 1, total, resolvedGenus);

    staged.add(
      StagedBatchSlide(
        id: slideId,
        fileName: item.fileName,
        specimen: Specimen(
          id: slideId,
          seed: i + 1,
          fileName: item.fileName,
          objective: objective,
          worms: const [],
          capturedAt: DateTime.now(),
          source: CaptureSource.batch,
          localPath: localPath,
        ),
        predictedGenus: resolvedGenus,
        boxes: boxes,
        imageBytes: item.bytes,
        objective: objective,
        aiConfidence: aiConfidence,
      ),
    );
  }

  return staged;
}

/// Human-in-the-Loop Batch Import Review screen:
/// Displays staged slides with editable bounding boxes (`rect`), genus labels,
/// and a bottom horizontal swipeable/scrollable thumbnail strip.
/// Commits to Supabase ONLY after explicit confirmation via modal.
class BatchImportReviewScreen extends ConsumerStatefulWidget {
  const BatchImportReviewScreen({
    super.key,
    required this.initialSlides,
    this.lifeStage = 'adult_female',
    this.onCommitOverride,
  });

  final List<StagedBatchSlide> initialSlides;
  final String lifeStage;
  final Future<List<Specimen>> Function(List<StagedBatchSlide> slides)? onCommitOverride;

  @override
  ConsumerState<BatchImportReviewScreen> createState() => _BatchImportReviewScreenState();
}

class _BatchImportReviewScreenState extends ConsumerState<BatchImportReviewScreen> {
  late final List<StagedBatchSlide> _slides = [...widget.initialSlides];
  int _index = 0;
  String? _selectedBoxId;
  CanvasTool _tool = CanvasTool.select;
  bool _committing = false;

  StagedBatchSlide get _current => _slides[_index];

  void _selectSlide(int idx) {
    if (idx < 0 || idx >= _slides.length) return;
    setState(() {
      _index = idx;
      _selectedBoxId = _slides[idx].boxes.firstOrNull?.id;
      _tool = CanvasTool.select;
    });
  }

  void _updateCurrentBoxes(List<Detection> boxes, {String? selectedId}) {
    setState(() {
      _slides[_index] = _current.copyWith(boxes: boxes);
      if (selectedId != null) {
        _selectedBoxId = selectedId;
      } else if (_selectedBoxId != null && !boxes.any((b) => b.id == _selectedBoxId)) {
        _selectedBoxId = boxes.firstOrNull?.id;
      }
    });
  }

  void _addBox(Rect rect) {
    final added = Detection(
      id: newUuid(),
      rect: rect,
      kind: BoxKind.confirmed,
      confidence: 1.0,
    );
    _updateCurrentBoxes([..._current.boxes, added], selectedId: added.id);
    setState(() => _tool = CanvasTool.select);
  }

  void _toggleSelectedClass() {
    final sid = _selectedBoxId;
    if (sid == null) return;
    final updated = [
      for (final b in _current.boxes)
        if (b.id == sid)
          b.copyWith(
            kind: b.kind == BoxKind.rejected ? BoxKind.confirmed : BoxKind.rejected,
            rejectReason: b.kind == BoxKind.rejected ? null : 'Debris (negative)',
          )
        else
          b,
    ];
    _updateCurrentBoxes(updated);
  }

  void _removeSelectedBox() {
    final sid = _selectedBoxId;
    if (sid == null) return;
    _updateCurrentBoxes(_current.boxes.where((b) => b.id != sid).toList());
  }

  Future<void> _pickGenus() async {
    final repo = ref.read(referenceRepositoryProvider);
    final picked = await showGenusPickerSheet(
      context,
      title: 'Verified genus for this slide',
      current: _current.predictedGenus,
      targetGenera: repo.targetGenera,
      allGenera: repo.allGenera,
    );
    if (picked != null && mounted) {
      setState(() {
        _slides[_index] = _current.copyWith(predictedGenus: picked);
      });
    }
  }

  void _applyGenusToAll() {
    final genus = _current.predictedGenus;
    setState(() {
      for (var i = 0; i < _slides.length; i++) {
        _slides[i] = _slides[i].copyWith(predictedGenus: genus);
      }
    });
    showToast(context, 'Applied genus label to all ${_slides.length} slides.');
  }

  Future<void> _confirmAndCommit() async {
    final distinctGenera = <String>{for (final s in _slides) s.predictedGenus}.toList()..sort();
    final approved = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        final k = ctx.k;
        final t = ctx.t;
        return Dialog(
          backgroundColor: k.surface,
          shape: const RoundedRectangleBorder(borderRadius: KRadius.sheetAll),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 460),
            child: Padding(
              padding: const EdgeInsets.all(KSpace.s24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Icon(KIcons.checkCircle, color: k.primary, size: KSize.iconLg),
                      const SizedBox(width: KSpace.s12),
                      Expanded(child: Text('Confirm batch detections & labels', style: t.title2)),
                    ],
                  ),
                  const SizedBox(height: KSpace.s16),
                  Text(
                    'Confirm that all imported images are properly detected and labeled?',
                    style: t.bodyStyle,
                  ),
                  const SizedBox(height: KSpace.s12),
                  StatusBanner(
                    title: '${_slides.length} slide${_slides.length == 1 ? '' : 's'} staged for Gold commit',
                    message: 'Only confirmed detections and labels will be written to Supabase.',
                    tone: BannerTone.info,
                  ),
                  const SizedBox(height: KSpace.s12),
                  Wrap(
                    spacing: KSpace.s8,
                    runSpacing: KSpace.s4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text('Genera:', style: t.captionStrong),
                      for (final g in distinctGenera) GenusName(g, style: t.calloutStrong),
                    ],
                  ),
                  const SizedBox(height: KSpace.s20),
                  Row(
                    children: [
                      Expanded(
                        child: KButton.secondary(
                          label: 'Cancel',
                          expand: true,
                          onPressed: () => Navigator.of(ctx).pop(false),
                        ),
                      ),
                      const SizedBox(width: KSpace.s12),
                      Expanded(
                        child: KButton(
                          label: 'Confirm',
                          icon: KIcons.check,
                          expand: true,
                          onPressed: () => Navigator.of(ctx).pop(true),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );

    if (approved != true || !mounted) return;

    setState(() => _committing = true);
    try {
      final committed = widget.onCommitOverride != null
          ? await widget.onCommitOverride!(_slides)
          : await ref.read(trainingRepositoryProvider).commitVerifiedBatch(
                slides: _slides,
                lifeStage: widget.lifeStage,
              );
      ref.invalidate(trainingSummaryProvider);
      ref.invalidate(reviewQueueSamplesProvider);
      ref.invalidate(specimensProvider);
      if (!mounted) return;
      showToast(context, 'Saved ${committed.length} verified Gold batch slide${committed.length == 1 ? '' : 's'}.');
      Navigator.of(context).pop(committed);
    } catch (e) {
      if (mounted) {
        showToast(context, 'Could not commit verified batch: $e');
      }
    } finally {
      if (mounted) setState(() => _committing = false);
    }
  }

  @override
  void initState() {
    super.initState();
    if (_slides.isNotEmpty) {
      _selectedBoxId = _slides.first.boxes.firstOrNull?.id;
    }
  }

  @override
  Widget build(BuildContext context) {
    final k = context.k;
    final t = context.t;

    if (_slides.isEmpty) {
      return Scaffold(
        appBar: const KNavBar(title: 'Batch scientist review'),
        body: EmptyState(
          art: LineArt.slides,
          message: 'No staged slides to review.',
          action: 'Back',
          onAction: () => Navigator.of(context).maybePop(),
        ),
      );
    }

    final slide = _current;
    final selectedBox = slide.boxes.where((b) => b.id == _selectedBoxId).firstOrNull;

    return Scaffold(
      appBar: KNavBar(
        title: 'Batch scientist review',
        subtitle: 'Slide ${_index + 1} of ${_slides.length} · ${slide.fileName}',
        onBack: _committing ? null : () => Navigator.of(context).maybePop(),
        actions: [
          KButton.tertiary(
            label: 'Discard',
            size: KButtonSize.compact,
            onPressed: _committing ? null : () => Navigator.of(context).maybePop(),
          ),
          const SizedBox(width: KSpace.s4),
          Padding(
            padding: const EdgeInsets.only(right: KSpace.s8),
            child: KButton(
              label: 'Confirm All Detections & Labels',
              icon: KIcons.checkCircle,
              size: KButtonSize.compact,
              loading: _committing,
              onPressed: _committing ? null : _confirmAndCommit,
            ),
          ),
        ],
      ),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: KSpace.s16, vertical: KSpace.s8),
            decoration: BoxDecoration(
              color: k.surface,
              border: Border(bottom: BorderSide(color: k.separator)),
            ),
            child: Row(
              children: [
                Icon(KIcons.info, size: 16, color: k.primary),
                const SizedBox(width: KSpace.s8),
                Expanded(
                  child: Text(
                    'Staging review only — nothing is saved to Supabase until you click Confirm All Detections & Labels.',
                    style: t.caption,
                  ),
                ),
                const SizedBox(width: KSpace.s8),
                Text('Genus:', style: t.caption),
                const SizedBox(width: KSpace.s4),
                GenusName(slide.predictedGenus, style: t.calloutStrong),
              ],
            ),
          ),
          Expanded(
            child: ColoredBox(
              color: k.canvas,
              child: BoxCanvas(
                specimen: slide.specimen,
                detections: slide.boxes,
                selectedId: _selectedBoxId,
                tool: _tool,
                allowEditAllBoxes: true,
                onSelect: (id) => setState(() => _selectedBoxId = id),
                onCreate: _addBox,
                onChange: (id, rect) {
                  _updateCurrentBoxes([
                    for (final b in slide.boxes) b.id == id ? b.copyWith(rect: rect) : b,
                  ]);
                },
              ),
            ),
          ),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: KSpace.s16, vertical: KSpace.s12),
            decoration: BoxDecoration(
              color: k.surface,
              border: Border(top: BorderSide(color: k.separator)),
            ),
            child: Wrap(
              spacing: KSpace.s8,
              runSpacing: KSpace.s8,
              crossAxisAlignment: WrapCrossAlignment.center,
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
                if (selectedBox != null) ...[
                  TraitChip(
                    label: selectedBox.kind == BoxKind.rejected ? 'Class: Negative debris' : 'Class: Nematode',
                    selected: true,
                    onTap: _toggleSelectedClass,
                  ),
                  TraitChip(
                    label: 'Delete box',
                    icon: KIcons.trash,
                    onTap: _removeSelectedBox,
                  ),
                ],
                KButton.secondary(
                  label: 'Change genus',
                  icon: KIcons.leaf,
                  size: KButtonSize.compact,
                  onPressed: _committing ? null : _pickGenus,
                ),
                KButton.tertiary(
                  label: 'Apply genus to all',
                  size: KButtonSize.compact,
                  onPressed: _committing || _slides.length < 2 ? null : _applyGenusToAll,
                ),
                KIconButton(
                  icon: KIcons.chevronLeft,
                  label: 'Previous slide',
                  onPressed: _index > 0 ? () => _selectSlide(_index - 1) : null,
                ),
                KIconButton(
                  icon: KIcons.chevronRight,
                  label: 'Next slide',
                  onPressed: _index < _slides.length - 1 ? () => _selectSlide(_index + 1) : null,
                ),
              ],
            ),
          ),
          Container(
            height: 122,
            decoration: BoxDecoration(
              color: k.background,
              border: Border(top: BorderSide(color: k.separator)),
            ),
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: KSpace.s16, vertical: KSpace.s8),
              itemCount: _slides.length,
              separatorBuilder: (_, _) => const SizedBox(width: KSpace.s8),
              itemBuilder: (context, i) {
                final item = _slides[i];
                final active = i == _index;
                return Pressable(
                  onTap: () => _selectSlide(i),
                  selected: active,
                  semanticLabel: 'Slide ${i + 1}, ${item.fileName}, ${item.predictedGenus}',
                  borderRadius: KRadius.smAll,
                  child: Container(
                    width: 108,
                    padding: const EdgeInsets.all(KSpace.s4),
                    decoration: BoxDecoration(
                      color: k.surface,
                      borderRadius: KRadius.smAll,
                      border: Border.all(
                        color: active ? k.primary : k.separator,
                        width: active ? 2 : 1,
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Expanded(
                          child: Stack(
                            fit: StackFit.expand,
                            children: [
                              ClipRRect(
                                borderRadius: BorderRadius.circular(6),
                                child: Micrograph(specimen: item.specimen),
                              ),
                              Positioned(
                                right: 4,
                                top: 4,
                                child: Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                                  decoration: BoxDecoration(
                                    color: item.boxes.isEmpty
                                        ? k.warning
                                        : k.canvas.withValues(alpha: 0.78),
                                    borderRadius: KRadius.pill,
                                  ),
                                  child: Text(
                                    '${item.boxes.length}',
                                    style: t.micro.copyWith(
                                      color: item.boxes.isEmpty ? k.onPrimary : k.overlayText,
                                      fontFeatures: KType.tabular,
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: KSpace.s4),
                        GenusName(
                          item.predictedGenus,
                          style: t.micro.copyWith(color: active ? k.primary : k.text),
                          maxLines: 1,
                          textAlign: TextAlign.center,
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
