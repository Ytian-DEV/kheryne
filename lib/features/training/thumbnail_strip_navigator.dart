import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../../core/theme/theme.dart';
import '../../core/widgets/widgets.dart';

/// Horizontal scrollable & swipeable thumbnail strip with desktop mouse-wheel /
/// drag scrolling, interactive scrollbar, and a bottom slider scrubber + prev/next controls.
class ThumbnailStripNavigator extends StatefulWidget {
  const ThumbnailStripNavigator({
    super.key,
    required this.itemCount,
    required this.activeIndex,
    required this.itemWidth,
    required this.onSelect,
    required this.itemBuilder,
    this.stripHeight = 108,
  });

  final int itemCount;
  final int activeIndex;
  final double itemWidth;
  final ValueChanged<int>? onSelect;
  final Widget Function(BuildContext context, int index, bool active) itemBuilder;
  final double stripHeight;

  @override
  State<ThumbnailStripNavigator> createState() => _ThumbnailStripNavigatorState();
}

class _ThumbnailStripNavigatorState extends State<ThumbnailStripNavigator> {
  final _scrollController = ScrollController();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToIndex(widget.activeIndex, jump: true));
  }

  @override
  void didUpdateWidget(covariant ThumbnailStripNavigator oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.activeIndex != oldWidget.activeIndex || widget.itemCount != oldWidget.itemCount) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToIndex(widget.activeIndex));
    }
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  void _scrollToIndex(int index, {bool jump = false}) {
    if (!mounted || !_scrollController.hasClients || widget.itemCount <= 0) return;
    final pos = _scrollController.position;
    if (!pos.hasContentDimensions) return;
    final pitch = widget.itemWidth + KSpace.s8;
    final itemCenter = KSpace.s16 + index * pitch + widget.itemWidth / 2;
    final target = (itemCenter - pos.viewportDimension / 2).clamp(0.0, pos.maxScrollExtent);
    if (jump || MediaQuery.maybeDisableAnimationsOf(context) == true) {
      _scrollController.jumpTo(target);
    } else {
      _scrollController.animateTo(
        target,
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOut,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final k = context.k;
    final t = context.t;
    final safeIndex = widget.itemCount <= 0 ? 0 : widget.activeIndex.clamp(0, widget.itemCount - 1);

    return Container(
      decoration: BoxDecoration(
        color: k.background,
        border: Border(top: BorderSide(color: k.separator)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            height: widget.stripHeight,
            child: Listener(
              onPointerSignal: (event) {
                if (event is PointerScrollEvent && _scrollController.hasClients) {
                  final pos = _scrollController.position;
                  final delta = event.scrollDelta.dy != 0 ? event.scrollDelta.dy : event.scrollDelta.dx;
                  final next = (_scrollController.offset + delta).clamp(0.0, pos.maxScrollExtent);
                  _scrollController.jumpTo(next);
                }
              },
              child: ScrollConfiguration(
                behavior: ScrollConfiguration.of(context).copyWith(
                  dragDevices: const {
                    PointerDeviceKind.touch,
                    PointerDeviceKind.mouse,
                    PointerDeviceKind.trackpad,
                    PointerDeviceKind.stylus,
                  },
                ),
                child: Scrollbar(
                  controller: _scrollController,
                  thumbVisibility: widget.itemCount > 1,
                  interactive: true,
                  child: ListView.separated(
                    controller: _scrollController,
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.symmetric(horizontal: KSpace.s16, vertical: KSpace.s8),
                    itemCount: widget.itemCount,
                    separatorBuilder: (_, _) => const SizedBox(width: KSpace.s8),
                    itemBuilder: (ctx, i) => widget.itemBuilder(ctx, i, i == safeIndex),
                  ),
                ),
              ),
            ),
          ),
          if (widget.itemCount > 1)
            Container(
              height: 36,
              padding: const EdgeInsets.symmetric(horizontal: KSpace.s12),
              decoration: BoxDecoration(
                color: k.surface,
                border: Border(top: BorderSide(color: k.separator)),
              ),
              child: Row(
                children: [
                  KIconButton(
                    icon: KIcons.chevronLeft,
                    label: 'Previous image',
                    size: 16,
                    dimension: 32,
                    onPressed: widget.onSelect != null && safeIndex > 0
                        ? () => widget.onSelect!(safeIndex - 1)
                        : null,
                  ),
                  Expanded(
                    child: SliderTheme(
                      data: SliderTheme.of(context).copyWith(
                        trackHeight: 4,
                        thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
                        overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
                        activeTrackColor: k.primary,
                        inactiveTrackColor: k.separator,
                        thumbColor: k.primary,
                      ),
                      child: Slider(
                        min: 0,
                        max: (widget.itemCount - 1).toDouble(),
                        divisions: widget.itemCount - 1,
                        value: safeIndex.toDouble(),
                        onChanged: widget.onSelect == null ? null : (v) => widget.onSelect!(v.round()),
                      ),
                    ),
                  ),
                  KIconButton(
                    icon: KIcons.chevronRight,
                    label: 'Next image',
                    size: 16,
                    dimension: 32,
                    onPressed: widget.onSelect != null && safeIndex < widget.itemCount - 1
                        ? () => widget.onSelect!(safeIndex + 1)
                        : null,
                  ),
                  const SizedBox(width: KSpace.s4),
                  Text(
                    '${safeIndex + 1} / ${widget.itemCount}',
                    style: t.micro.copyWith(fontFeatures: KType.tabular, color: k.textSecondary),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
