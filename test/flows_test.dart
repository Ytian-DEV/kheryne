import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kheryne/core/data/ml_server_client.dart';
import 'package:kheryne/core/data/training_repository.dart';
import 'package:kheryne/core/layout/form_factor.dart';
import 'package:kheryne/core/models/models.dart';
import 'package:kheryne/core/theme/theme.dart';
import 'package:kheryne/core/widgets/widgets.dart';
import 'package:kheryne/features/identify/identification_screen.dart';
import 'package:kheryne/features/identify/identify_controller.dart';
import 'package:kheryne/features/training/batch_review_view.dart';
import 'package:kheryne/features/training/training_job_controller.dart';
import 'package:kheryne/features/training/training_screen.dart';
import 'package:kheryne/features/training/verified_genus_gallery_screen.dart';
import 'package:kheryne/mock/genera.dart';
import 'package:kheryne/mock/specimens.dart';

import 'helpers/harness.dart';

Future<void> settle(WidgetTester tester, [int frames = 10]) async {
  for (var i = 0; i < frames; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

void main() {
  testWidgets('box flow: pink → check → green → analyze → report', (tester) async {
    await pumpApp(tester, '/identify/sp-39');

    // Two pink candidates are plotted.
    final boxes = tester.widgetList<DetectionBox>(find.byType(DetectionBox)).toList();
    expect(boxes.where((b) => b.detection.kind == BoxKind.ai), hasLength(2));
    expect(find.text('2 detected'), findsOneWidget);

    // Analyze is disabled until a box is confirmed.
    expect(find.text('Analyze nematode'), findsOneWidget);

    // Tap the first candidate → popover → Check if nematode.
    await tester.tapAt(tester.getCenter(find.byType(DetectionBox).first));
    await settle(tester);
    expect(find.text('Check if nematode'), findsOneWidget);
    await tester.tap(find.text('Check if nematode'));
    await settle(tester);

    final confirmed = tester.widgetList<DetectionBox>(find.byType(DetectionBox)).where((b) => b.detection.kind == BoxKind.confirmed);
    expect(confirmed, hasLength(1), reason: 'checked candidate turns green');

    // Tap the green box → Analyze nematode → report.
    await tester.tapAt(tester.getCenter(find.byWidget(confirmed.first)));
    await settle(tester);
    await tester.tap(find.text('Analyze nematode').first);
    await settle(tester, 30);
    expect(find.textContaining('CLASSIFICATION'), findsOneWidget);
    expect(find.textContaining('Kheryne supports identification'), findsWidgets);
  });

  testWidgets('drawing a purple box in draw mode', (tester) async {
    await pumpApp(tester, '/identify/sp-39');
    await tester.tap(find.text('Draw box'));
    await settle(tester);
    final canvas = tester.getRect(find.byType(BoxCanvas));
    final start = canvas.topLeft + Offset(canvas.width * 0.12, canvas.height * 0.15);
    final g = await tester.startGesture(start);
    await g.moveBy(const Offset(40, 30));
    await g.moveBy(const Offset(40, 30));
    await g.up();
    await settle(tester);
    final user = tester.widgetList<DetectionBox>(find.byType(DetectionBox)).where((b) => b.detection.kind == BoxKind.user);
    expect(user, hasLength(1));
    expect(find.textContaining('1 marked by you'), findsOneWidget);
  });

  testWidgets('a box far from any body is rejected with an X and label', (tester) async {
    await pumpApp(tester, '/identify/sp-39');
    await tester.tap(find.text('Draw box'));
    await settle(tester);
    final canvas = tester.getRect(find.byType(BoxCanvas));
    final g = await tester.startGesture(canvas.topLeft + Offset(canvas.width * 0.12, canvas.height * 0.12));
    await g.moveBy(const Offset(30, 30));
    await g.moveBy(const Offset(10, 10));
    await g.up();
    await settle(tester);
    await tester.tap(find.text('Check if nematode'));
    await settle(tester);
    expect(find.text('Not a nematode'), findsOneWidget);
    expect(find.byIcon(KIcons.close), findsWidgets);
  });

  testWidgets('Android back returns from a pushed screen', (tester) async {
    await pumpApp(tester, '/home');
    await tester.tap(find.text('Upload photo'));
    await settle(tester);
    expect(find.text('Choose a photo'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await settle(tester);
    expect(find.text('Choose a photo'), findsNothing);
    expect(find.text('Start live scan'), findsWidgets);
  });

  testWidgets('Windows: Ctrl+O opens Import', (tester) async {
    await pumpApp(tester, '/workspace', desktop: true);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyO);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await settle(tester);
    expect(find.text('Drop micrographs or a folder here'), findsOneWidget);
  });

  testWidgets('Windows: + zooms the workspace canvas', (tester) async {
    await pumpApp(tester, '/workspace', desktop: true);
    expect(find.text('100%'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.equal);
    await settle(tester);
    expect(find.text('125%'), findsOneWidget);
  });

  testWidgets('genus names render in italics everywhere', (tester) async {
    final genera = {for (final g in philippineGenera) g.name};
    var checked = 0;
    for (final route in [
      '/home',
      '/report/r-100',
      '/history',
      '/gallery',
      '/gallery/genus/Pratylenchus',
      '/tools/key?from=r-100',
      '/tools/training',
      '/report/r-100/pdf',
    ]) {
      await pumpApp(tester, route);
      for (final rt in tester.widgetList<RichText>(find.byType(RichText))) {
        void visit(InlineSpan span, TextStyle inherited) {
          if (span is! TextSpan) return;
          final style = inherited.merge(span.style);
          final text = span.text ?? '';
          for (final g in genera) {
            // Family names (Pratylenchidae) contain the genus stem; match whole words only.
            if (RegExp(r'\b' '$g' r'\b').hasMatch(text)) {
              checked++;
              expect(style.fontStyle, FontStyle.italic, reason: '"$text" on $route');
            }
          }
          for (final c in span.children ?? const <InlineSpan>[]) {
            visit(c, style);
          }
        }

        visit(rt.text, const TextStyle());
      }
    }
    expect(checked, greaterThan(20), reason: 'the check must actually see genus names');
  });

  testWidgets('text scaling to 130% does not overflow key screens', (tester) async {
    for (final route in ['/home', '/report/r-107', '/history', '/settings', '/tools/key', '/tools/training', '/auth']) {
      await pumpApp(tester, route, textScale: 1.3);
      expect(tester.takeException(), isNull, reason: route);
    }
  });

  testWidgets('lab dataset & review queue switches between curation, review queue, and stats', (tester) async {
    await pumpApp(tester, '/tools/training');
    expect(find.text('Select a slide or bulk-import a folder'), findsOneWidget);
    expect(find.text('Bulk import folder'), findsOneWidget);

    await tester.tap(find.text('My submissions'));
    await settle(tester);
    expect(find.textContaining('submitted any slides yet'), findsOneWidget);

    await tester.tap(find.text('Dataset stats'));
    await settle(tester);
    expect(find.text('TRAINING PIPELINE SUMMARY'), findsOneWidget);
    expect(find.text('Criconema'), findsOneWidget);
    expect(find.text('Export YOLO + Classifier Dataset'), findsOneWidget);
  });

  testWidgets('auth screen switches between sign in and create account and supports offline mode', (tester) async {
    await pumpApp(tester, '/auth');
    expect(find.text('Sync across phone and lab computer'), findsOneWidget);
    expect(find.text('Continue with Google'), findsOneWidget);

    await tester.tap(find.text('Create account').first);
    await settle(tester);
    expect(find.text('Full name (shown on reports)'), findsOneWidget);

    await tester.tap(find.text('Use offline'));
    await settle(tester);
    expect(find.text('Start live scan'), findsWidgets);
  });

  testWidgets('possible nematode partial crop shows override popup and partial-view report badge', (tester) async {
    await pumpApp(tester, '/identify/sp-39');

    final container = ProviderScope.containerOf(tester.element(find.byType(IdentificationScreen)));
    final ctrl = container.read(identifyControllerProvider('sp-39').notifier);
    final st = container.read(identifyControllerProvider('sp-39'));
    final firstWorm = st.specimen!.worms.firstWhere((w) => w.isNematode).bounds;

    // Add a user box covering only ~25% of the nematode body (partial view),
    // then tap it to open the action popover.
    final partial = Rect.fromLTWH(firstWorm.left, firstWorm.top, firstWorm.width * 0.5, firstWorm.height * 0.5);
    ctrl.addUserBox(partial);
    await settle(tester);
    final userBox = find.byWidgetPredicate((w) => w is DetectionBox && w.detection.kind == BoxKind.user);
    await tester.tapAt(tester.getCenter(userBox.first));
    await settle(tester);

    expect(find.text('Check if nematode'), findsOneWidget);
    await tester.tap(find.text('Check if nematode'));
    await settle(tester);

    // Must flag as Possible Nematode instead of bluntly rejecting as Not a nematode.
    expect(find.text('Possible Nematode'), findsWidgets);
    expect(find.text('Not a nematode'), findsNothing);
    expect(find.text('Analyze anyway…'), findsWidgets);

    await tester.tap(find.text('Analyze anyway…').first);
    await settle(tester);

    expect(
      find.text('Possible nematode detected. For accurate analysis, we recommend uploading a clearer, full head-to-tail image of the nematode.'),
      findsOneWidget,
    );
    expect(find.text('Upload Better Image'), findsOneWidget);
    expect(find.text('Proceed Anyway'), findsOneWidget);

    await tester.tap(find.text('Proceed Anyway'));
    await settle(tester, 30);

    expect(find.text('Partial view · low confidence'), findsOneWidget);
    expect(find.textContaining('Partial nematode view · Scientist override'), findsOneWidget);
  });

  testWidgets('batch import scientist review renders horizontal genus strip and requires modal confirmation', (tester) async {
    await loadAppFonts();
    tester.view.physicalSize = const Size(1280, 820);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final s1 = makeSpecimen(101, capturedAt: fixedNow, fileName: 'pra_01.jpg');
    final s2 = makeSpecimen(102, capturedAt: fixedNow, fileName: 'cri_02.jpg');
    final staged = [
      StagedBatchSlide(
        id: 'b1',
        fileName: 'pra_01.jpg',
        specimen: s1,
        predictedGenus: 'Pratylenchus',
        boxes: const [
          Detection(id: 'd1', rect: Rect.fromLTRB(0.2, 0.2, 0.8, 0.8), kind: BoxKind.confirmed, confidence: 0.94),
        ],
      ),
      StagedBatchSlide(
        id: 'b2',
        fileName: 'cri_02.jpg',
        specimen: s2,
        predictedGenus: 'Criconema',
        boxes: const [
          Detection(id: 'd2', rect: Rect.fromLTRB(0.25, 0.2, 0.75, 0.85), kind: BoxKind.confirmed, confidence: 0.91),
        ],
      ),
    ];

    var commitCalls = 0;
    await tester.pumpWidget(
      ProviderScope(
        child: FormFactorScope(
          value: const FormFactor(isDesktop: true),
          child: MaterialApp(
            theme: KheryneTheme.light(),
            home: BatchImportReviewScreen(
              initialSlides: staged,
              onCommitOverride: (slides) async {
                commitCalls++;
                return [for (final s in slides) s.specimen];
              },
            ),
          ),
        ),
      ),
    );
    await settle(tester);

    // No auto-commit before confirmation.
    expect(commitCalls, 0);
    expect(find.text('Pratylenchus'), findsWidgets);
    expect(find.text('Criconema'), findsWidgets);

    // Bottom slider scrubber & prev/next controls navigate beyond visible slides.
    expect(find.byType(Slider), findsOneWidget);
    expect(find.text('1 / 2'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('Next image'));
    await settle(tester);
    expect(find.text('2 / 2'), findsOneWidget);
    expect(find.text('Slide 2 of 2 · cri_02.jpg'), findsOneWidget);

    // Verify bottom strip genus names are italic.
    for (final gn in tester.widgetList<GenusName>(find.byType(GenusName))) {
      final t = tester.widget<Text>(find.descendant(of: find.byWidget(gn), matching: find.byType(Text)).first);
      expect(t.style?.fontStyle, FontStyle.italic);
    }

    await tester.tap(find.text('Confirm All Detections & Labels'));
    await settle(tester);
    expect(find.text('Confirm that all imported images are properly detected and labeled?'), findsOneWidget);

    // Cancelling keeps commitCount at 0.
    await tester.tap(find.text('Cancel'));
    await settle(tester);
    expect(commitCalls, 0);

    // Confirming commits once.
    await tester.tap(find.text('Confirm All Detections & Labels'));
    await settle(tester);
    await tester.tap(find.text('Confirm'));
    await settle(tester);
    expect(commitCalls, 1);
  });

  testWidgets('clickable verified samples per genus opens read-only viewer and protects edit mode with accuracy warning', (tester) async {
    final sample = TrainingSample(
      id: 'ts-1',
      submittedBy: 'sci-1',
      sourceType: TrainingSource.scientistLab,
      reviewStatus: ReviewStatus.verifiedGold,
      storagePath: 'sci-1/lab_ts-1.jpg',
      fileName: 'pratylenchus_gold_01.jpg',
      objective: 40,
      lifeStage: 'adult_female',
      createdAt: fixedNow,
      verifiedOrder: 'Rhabditida',
      verifiedFamily: 'Pratylenchidae',
      verifiedGenus: 'Pratylenchus',
      reviewNotes: 'Clear short pharyngeal overlap.',
      annotations: const [
        TrainingAnnotation(
          id: 'ta-1',
          rect: Rect.fromLTRB(0.2, 0.25, 0.8, 0.75),
          classLabel: 'nematode',
          genusLabel: 'Pratylenchus',
          isGroundTruth: true,
        ),
      ],
    );

    await pumpApp(
      tester,
      '/tools/training',
      desktop: true,
      overrides: [
        trainingSummaryProvider.overrideWith(
          (ref) async => const DatasetSummary(
            goldCount: 1,
            perGenusVerified: {'Pratylenchus': 1},
          ),
        ),
        verifiedGenusSamplesProvider('Pratylenchus').overrideWith((ref) async => [sample]),
      ],
    );

    await tester.tap(find.text('Dataset stats'));
    await settle(tester);

    expect(find.text('1 verified'), findsOneWidget);
    await tester.tap(find.text('Pratylenchus').first);
    await settle(tester);

    // Default read-only mode.
    expect(find.text('Read-only verified sample'), findsOneWidget);
    expect(find.text('Clear short pharyngeal overlap.'), findsOneWidget);
    expect(find.text('Edit Detection'), findsOneWidget);
    expect(find.text('Save Changes'), findsNothing);

    // Protected Edit Detection warning popup.
    await tester.tap(find.text('Edit Detection'));
    await settle(tester);

    expect(find.text('Are you sure you want to edit this verified nematode detection?'), findsOneWidget);
    expect(
      find.text(
        'Note: Editing verified detections modifies the training dataset and will directly impact the model\'s detection accuracy—this may either improve or reduce model performance.',
      ),
      findsOneWidget,
    );

    await tester.tap(find.text('Confirm Edit'));
    await settle(tester);

    expect(find.text('Editing unlocked'), findsOneWidget);
    expect(find.text('Save Changes'), findsOneWidget);
  });

  testWidgets('dataset stats shows live stage, epoch, and elapsed timer while training runs in background', (tester) async {
    await pumpApp(
      tester,
      '/tools/training',
      desktop: true,
      overrides: [
        trainingJobProvider.overrideWith(_FakeRunningTrainingJob.new),
      ],
    );

    await tester.tap(find.text('Dataset stats'));
    await settle(tester);

    expect(find.text('Stage 2/2 · Genus Classifier (Epoch 12/24)'), findsOneWidget);
    expect(find.text('78% · 4m 18s'), findsOneWidget);
    expect(find.text('Validation accuracy: 96.4%'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
  });
}

class _FakeRunningTrainingJob extends TrainingJobController {
  @override
  MlTrainStatus build() => const MlTrainStatus(
        jobId: 'job-1',
        state: 'running',
        stage: 'classifier',
        stageLabel: 'Stage 2/2 · Genus Classifier (Epoch 12/24)',
        detail: 'Validation accuracy: 96.4%',
        progress: 0.78,
        currentEpoch: 12,
        totalEpochs: 24,
        elapsedSeconds: 258,
      );

  @override
  Future<void> syncFromServer() async {}
}
