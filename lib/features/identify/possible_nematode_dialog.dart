import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/models.dart';
import '../../core/providers.dart';
import '../../core/theme/theme.dart';
import '../../core/widgets/widgets.dart';
import '../workspace/workspace_controller.dart';

enum PossibleNematodeAction { uploadBetterImage, proceedAnyway }

const _replacementImageGroup = XTypeGroup(
  label: 'Microscope images',
  extensions: ['jpg', 'jpeg', 'png', 'webp', 'tif', 'tiff'],
);

/// Scientist Override warning popup shown when attempting to analyze a
/// partial / morphologically similar crop flagged as `BoxKind.possible`.
Future<PossibleNematodeAction?> showPossibleNematodeOverrideDialog(BuildContext context) {
  return showDialog<PossibleNematodeAction>(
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
                      child: Text('Possible nematode detected', style: t.title2),
                    ),
                    KIconButton(
                      icon: KIcons.close,
                      label: 'Cancel',
                      onPressed: () => Navigator.of(ctx).pop(),
                    ),
                  ],
                ),
                const SizedBox(height: KSpace.s16),
                Text(
                  'Possible nematode detected. For accurate analysis, we recommend uploading a clearer, full head-to-tail image of the nematode.',
                  style: t.bodyStyle,
                ),
                const SizedBox(height: KSpace.s12),
                const StatusBanner(
                  title: 'Incomplete morphology lowers confidence',
                  message:
                      'Proceeding without a complete head, stylet, and tail view will mark the resulting report with a partial-view / low-confidence warning badge.',
                  tone: BannerTone.warning,
                ),
                const SizedBox(height: KSpace.s20),
                KButton(
                  label: 'Upload Better Image',
                  icon: KIcons.upload,
                  expand: true,
                  onPressed: () => Navigator.of(ctx).pop(PossibleNematodeAction.uploadBetterImage),
                ),
                const SizedBox(height: KSpace.s8),
                KButton.secondary(
                  label: 'Proceed Anyway',
                  icon: KIcons.scan,
                  expand: true,
                  onPressed: () => Navigator.of(ctx).pop(PossibleNematodeAction.proceedAnyway),
                ),
                const SizedBox(height: KSpace.s4),
                KButton.tertiary(
                  label: 'Cancel',
                  expand: true,
                  size: KButtonSize.compact,
                  onPressed: () => Navigator.of(ctx).pop(),
                ),
              ],
            ),
          ),
        ),
      );
    },
  );
}

/// Opens the native file picker to import a clearer head-to-tail slide image.
Future<Specimen?> pickBetterMicrographFile(BuildContext context, WidgetRef ref) async {
  final hybrid = ref.read(hybridRepositoryProvider);
  if (hybrid == null) {
    final all = await ref.read(identificationRepositoryProvider).specimens();
    final pick = all.firstOrNull;
    if (pick != null) {
      ref.read(workspaceProvider.notifier).importAll([pick]);
    }
    return pick;
  }
  final file = await openFile(acceptedTypeGroups: const [_replacementImageGroup]);
  if (file == null) return null;
  final bytes = await file.readAsBytes();
  final imported = await hybrid.importImageBytes(fileName: file.name, bytes: bytes);
  ref.invalidate(specimensProvider);
  ref.read(workspaceProvider.notifier).importAll([imported]);
  return imported;
}
