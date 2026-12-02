import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/data/training_repository.dart';
import '../../core/models/models.dart';
import '../../core/models/serialization.dart';
import '../../core/providers.dart';
import '../../core/theme/theme.dart';
import '../../core/utils/format.dart';
import '../../core/widgets/widgets.dart';
import 'genus_picker_sheet.dart';
import 'training_screen.dart';

/// Verified Gold & Silver samples for a single genus, joined with `training_annotations`.
final verifiedGenusSamplesProvider = FutureProvider.family<List<TrainingSample>, String>(
  (ref, genus) => ref.watch(trainingRepositoryProvider).listVerifiedSamplesByGenus(genus),
);

/// Read-only gallery for verified samples per genus with a protected "Edit Detection" flow.
class VerifiedGenusGalleryScreen extends ConsumerStatefulWidget {
  const VerifiedGenusGalleryScreen({super.key, required this.genusName});

  final String genusName;

  @override
  ConsumerState<VerifiedGenusGalleryScreen> createState() => _VerifiedGenusGalleryScreenState();
}

class _VerifiedGenusGalleryScreenState extends ConsumerState<VerifiedGenusGalleryScreen> {
  int _index = 0;
  String? _loadedSampleId;
  bool _editUnlocked = false;
  bool _saving = false;
  CanvasTool _tool = CanvasTool.select;
  String? _selectedBoxId;
  late String _draftGenus = widget.genusName;
  List<Detection> _draftBoxes = const [];
  final _notesController = TextEditingController();

  @override
  void dispose() {
    _notesController.dispose();
    super.dispose();
  }

  void _syncSampleState(TrainingSample sample, {bool resetEditLock = false}) {
    if (_loadedSampleId == sample.id && !resetEditLock) return;
    _loadedSampleId = sample.id;
    _editUnlocked = false;
    _tool = CanvasTool.select;
    _draftGenus = sample.verifiedGenus ?? widget.genusName;
    _draftBoxes = [
      for (final a in sample.annotations)
        Detection(
          id: a.id,
          rect: a.rect,
          kind: a.classLabel == 'debris' ? BoxKind.rejected : BoxKind.confirmed,
          confidence: a.confidence ?? 1.0,
          rejectReason: a.classLabel == 'debris' ? 'Debris (negative)' : null,
        ),
    ];
    _selectedBoxId = _draftBoxes.firstOrNull?.id;
    _notesController.text = sample.reviewNotes;
  }

  Specimen _previewSpecimen(TrainingSample s, int idx) => Specimen(
        id: s.id,
        seed: idx + 1,
        fileName: s.fileName,
        objective: s.objective,
        worms: const [],
        capturedAt: s.createdAt,
        source: CaptureSource.batch,
        storagePath: s.storagePath,
        imageUrl: s.imageUrl,
      );

  Future<void> _requestUnlockEdit() async {
    final confirmed = await showDialog<bool>(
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
                      Container(
                        width: 38,
                        height: 38,
                        decoration: BoxDecoration(
                          color: k.warning.withValues(alpha: 0.16),
                          shape: BoxShape.circle,
                        ),
                        child: Icon(KIcons.warning, color: k.warning, size: KSize.icon),
                      ),
                      const SizedBox(width: KSpace.s12),
                      Expanded(
                        child: Text(
                          'Are you sure you want to edit this verified nematode detection?',
                          style: t.title2,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: KSpace.s16),
                  const StatusBanner(
                    title: 'Accuracy Impact Note',
                    message:
                        'Note: Editing verified detections modifies the training dataset and will directly impact the model\'s detection accuracy—this may either improve or reduce model performance.',
                    tone: BannerTone.warning,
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
                          label: 'Confirm Edit',
                          icon: KIcons.pencil,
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

    if (confirmed == true && mounted) {
      setState(() {
        _editUnlocked = true;
        _selectedBoxId ??= _draftBoxes.firstOrNull?.id;
      });
    }
  }

  Future<void> _pickGenus() async {
    if (!_editUnlocked) return;
    final repo = ref.read(referenceRepositoryProvider);
    final picked = await showGenusPickerSheet(
      context,
      title: 'Verified genus label',
      current: _draftGenus,
      targetGenera: repo.targetGenera,
      allGenera: repo.allGenera,
    );
    if (picked != null && mounted) {
      setState(() => _draftGenus = picked);
    }
  }

  void _addBox(Rect rect) {
    if (!_editUnlocked) return;
    final added = Detection(
      id: newUuid(),
      rect: rect,
      kind: BoxKind.confirmed,
      confidence: 1.0,
    );
    setState(() {
      _draftBoxes = [..._draftBoxes, added];
      _selectedBoxId = added.id;
      _tool = CanvasTool.select;
    });
  }

  void _toggleSelectedClass() {
    if (!_editUnlocked || _selectedBoxId == null) return;
    setState(() {
      _draftBoxes = [
        for (final b in _draftBoxes)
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

  void _removeSelectedBox() {
    if (!_editUnlocked || _selectedBoxId == null) return;
    setState(() {
      _draftBoxes = _draftBoxes.where((b) => b.id != _selectedBoxId).toList();
      _selectedBoxId = _draftBoxes.firstOrNull?.id;
    });
  }

  Future<void> _saveChanges(TrainingSample sample) async {
    if (_draftBoxes.isEmpty) {
      showToast(context, 'Keep at least one bounding box before saving.');
      return;
    }
    setState(() => _saving = true);
    try {
      final annotations = [
        for (final b in _draftBoxes)
          TrainingAnnotation(
            id: b.id,
            rect: b.rect,
            classLabel: b.kind == BoxKind.rejected ? 'debris' : 'nematode',
            genusLabel: b.kind == BoxKind.rejected ? null : _draftGenus,
            confidence: 1.0,
            isGroundTruth: true,
          ),
      ];
      await ref.read(trainingRepositoryProvider).updateVerifiedSampleDetection(
            sampleId: sample.id,
            verifiedGenus: _draftGenus,
            annotations: annotations,
            reviewNotes: _notesController.text,
          );
      ref.invalidate(verifiedGenusSamplesProvider(widget.genusName));
      if (_draftGenus != widget.genusName) {
        ref.invalidate(verifiedGenusSamplesProvider(_draftGenus));
      }
      ref.invalidate(trainingSummaryProvider);
      if (!mounted) return;
      setState(() => _editUnlocked = false);
      showToast(context, 'Saved updated verified detection & Gold audit state.');
    } catch (e) {
      if (mounted) {
        showToast(context, 'Could not save verified detection edits: $e');
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final k = context.k;
    final t = context.t;
    final samplesAsync = ref.watch(verifiedGenusSamplesProvider(widget.genusName));
    final now = ref.watch(clockProvider)();

    return Scaffold(
      appBar: KNavBar(
        title: 'Verified samples',
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: KSpace.s12),
            child: Center(
              child: GenusName(
                widget.genusName,
                style: t.headline.copyWith(color: k.primary),
              ),
            ),
          ),
        ],
      ),
      body: AsyncView<List<TrainingSample>>(
        value: samplesAsync,
        onRetry: () => ref.invalidate(verifiedGenusSamplesProvider(widget.genusName)),
        loading: const Padding(
          padding: EdgeInsets.all(KSpace.s16),
          child: SkeletonBlock(height: 360, radius: KRadius.card),
        ),
        isEmpty: (list) => list.isEmpty,
        empty: Center(
          child: Padding(
            padding: const EdgeInsets.all(KSpace.s24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const LineArtView(LineArt.emptySlide, size: 88),
                const SizedBox(height: KSpace.s16),
                Text.rich(
                  TextSpan(
                    style: t.headline,
                    children: [
                      const TextSpan(text: 'No verified samples yet for '),
                      genusSpan(widget.genusName),
                      const TextSpan(text: '.'),
                    ],
                  ),
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: KSpace.s4),
                Text(
                  'Confirmed Gold or Silver samples for this genus will appear here.',
                  style: t.caption,
                  textAlign: TextAlign.center,
                ),
              ],
            ),
          ),
        ),
        data: (samples) {
          final safeIndex = _index.clamp(0, samples.length - 1);
          final sample = samples[safeIndex];
          _syncSampleState(sample);
          final preview = _previewSpecimen(sample, safeIndex);
          final selectedBox = _draftBoxes.where((b) => b.id == _selectedBoxId).firstOrNull;

          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: KSpace.s16, vertical: KSpace.s12),
                decoration: BoxDecoration(
                  color: k.surface,
                  border: Border(bottom: BorderSide(color: k.separator)),
                ),
                child: Wrap(
                  spacing: KSpace.s12,
                  runSpacing: KSpace.s8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    StatusChip(
                      label: _editUnlocked ? 'Editing unlocked' : 'Read-only verified sample',
                      icon: _editUnlocked ? KIcons.pencil : KIcons.lock,
                      color: _editUnlocked ? k.warning : k.success,
                      filled: true,
                    ),
                    Text(
                      '${safeIndex + 1} / ${samples.length} · ${sample.fileName} · ${sample.objective}× · ${relative(sample.createdAt, now)}',
                      style: t.caption,
                    ),
                    if (!_editUnlocked)
                      KButton.secondary(
                        label: 'Edit Detection',
                        icon: KIcons.pencil,
                        size: KButtonSize.compact,
                        onPressed: _requestUnlockEdit,
                      )
                    else ...[
                      KButton.secondary(
                        label: 'Cancel',
                        size: KButtonSize.compact,
                        onPressed: _saving
                            ? null
                            : () => setState(() {
                                  _loadedSampleId = null;
                                  _syncSampleState(sample, resetEditLock: true);
                                }),
                      ),
                      KButton(
                        label: 'Save Changes',
                        icon: KIcons.save,
                        size: KButtonSize.compact,
                        loading: _saving,
                        onPressed: _saving ? null : () => _saveChanges(sample),
                      ),
                    ],
                  ],
                ),
              ),
              Expanded(
                child: ListView(
                  padding: const EdgeInsets.all(KSpace.s16),
                  children: [
                    ClipRRect(
                      borderRadius: KRadius.sheetAll,
                      child: SizedBox(
                        height: 360,
                        child: ColoredBox(
                          color: k.canvas,
                          child: BoxCanvas(
                            specimen: preview,
                            detections: _draftBoxes,
                            selectedId: _selectedBoxId,
                            tool: _editUnlocked ? _tool : CanvasTool.select,
                            allowEditAllBoxes: _editUnlocked,
                            readOnly: !_editUnlocked,
                            onSelect: (id) => setState(() => _selectedBoxId = id),
                            onCreate: _editUnlocked ? _addBox : null,
                            onChange: _editUnlocked
                                ? (id, rect) => setState(() {
                                      _draftBoxes = [
                                        for (final b in _draftBoxes)
                                          b.id == id ? b.copyWith(rect: rect) : b,
                                      ];
                                    })
                                : null,
                          ),
                        ),
                      ),
                    ),
                    if (_editUnlocked) ...[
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
                          if (selectedBox != null) ...[
                            TraitChip(
                              label: selectedBox.kind == BoxKind.rejected
                                  ? 'Class: Negative debris'
                                  : 'Class: Nematode',
                              selected: true,
                              onTap: _toggleSelectedClass,
                            ),
                            TraitChip(
                              label: 'Delete box',
                              icon: KIcons.trash,
                              onTap: _removeSelectedBox,
                            ),
                          ],
                        ],
                      ),
                    ],
                    const SizedBox(height: KSpace.s16),
                    KListSection(
                      header: 'ANNOTATION & AUDIT DETAILS',
                      children: [
                        KListRow(
                          title: 'Genus label',
                          leading: KIcons.leaf,
                          trailing: GenusName(_draftGenus, style: t.calloutStrong),
                          chevron: _editUnlocked,
                          onTap: _editUnlocked ? _pickGenus : null,
                        ),
                        KListRow(
                          title: 'Review status',
                          value: sample.reviewStatus.label,
                        ),
                        KListRow(
                          title: 'Bounding boxes',
                          value: '${_draftBoxes.length}',
                        ),
                      ],
                    ),
                    const SizedBox(height: KSpace.s16),
                    Text('REVIEW NOTES', style: t.sectionHeader),
                    const SizedBox(height: KSpace.s8),
                    if (_editUnlocked)
                      TextField(
                        controller: _notesController,
                        minLines: 2,
                        maxLines: 4,
                        decoration: const InputDecoration(
                          hintText: 'Add scientist verification or morphological notes…',
                        ),
                      )
                    else
                      KCard(
                        child: Text(
                          sample.reviewNotes.trim().isEmpty ? 'No review notes recorded.' : sample.reviewNotes,
                          style: t.bodyStyle.copyWith(
                            color: sample.reviewNotes.trim().isEmpty ? k.textSecondary : k.text,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              Container(
                height: 112,
                decoration: BoxDecoration(
                  color: k.background,
                  border: Border(top: BorderSide(color: k.separator)),
                ),
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: KSpace.s16, vertical: KSpace.s8),
                  itemCount: samples.length,
                  separatorBuilder: (_, _) => const SizedBox(width: KSpace.s8),
                  itemBuilder: (context, i) {
                    final s = samples[i];
                    final active = i == safeIndex;
                    return Pressable(
                      onTap: _saving
                          ? null
                          : () => setState(() {
                                _index = i;
                                _loadedSampleId = null;
                                _syncSampleState(s, resetEditLock: true);
                              }),
                      selected: active,
                      semanticLabel: 'Verified sample ${i + 1}, ${s.fileName}',
                      borderRadius: KRadius.smAll,
                      child: Container(
                        width: 96,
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
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(6),
                                child: Micrograph(specimen: _previewSpecimen(s, i)),
                              ),
                            ),
                            const SizedBox(height: KSpace.s4),
                            GenusName(
                              s.verifiedGenus ?? widget.genusName,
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
          );
        },
      ),
    );
  }
}
