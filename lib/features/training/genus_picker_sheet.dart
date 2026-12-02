import 'package:flutter/material.dart';

import '../../core/models/models.dart';
import '../../core/theme/theme.dart';
import '../../core/widgets/widgets.dart';

/// Infers a nematode genus name from a file or folder name when present.
String? inferGenusFromFileName(String fileName, List<GenusInfo> allGenera) {
  if (fileName.trim().isEmpty) return null;
  final lower = fileName.toLowerCase();
  final sorted = [...allGenera]..sort((a, b) => b.name.length.compareTo(a.name.length));
  for (final g in sorted) {
    final gLower = g.name.toLowerCase();
    if (RegExp('(^|[^a-z])$gLower([^a-z]|\$)').hasMatch(lower)) {
      return g.name;
    }
  }
  return null;
}

/// Searchable bottom sheet picker across the 20 Philippine target genera and
/// all NeMys 2026 plant-parasitic genera (plus custom genus fallback).
Future<String?> showGenusPickerSheet(
  BuildContext context, {
  required String title,
  required String current,
  required List<GenusInfo> targetGenera,
  required List<GenusInfo> allGenera,
}) {
  return showKBottomSheet<String>(
    context,
    title: title,
    initial: 0.85,
    detents: const [0.65, 0.85, 0.95],
    builder: (ctx, scrollController) => _GenusPickerList(
      scrollController: scrollController,
      current: current,
      targetGenera: targetGenera,
      allGenera: allGenera,
    ),
  );
}

class _GenusPickerList extends StatefulWidget {
  const _GenusPickerList({
    required this.scrollController,
    required this.current,
    required this.targetGenera,
    required this.allGenera,
  });

  final ScrollController scrollController;
  final String current;
  final List<GenusInfo> targetGenera;
  final List<GenusInfo> allGenera;

  @override
  State<_GenusPickerList> createState() => _GenusPickerListState();
}

class _GenusPickerListState extends State<_GenusPickerList> {
  String _query = '';

  bool _matches(GenusInfo g, String q) {
    if (q.isEmpty) return true;
    return g.name.toLowerCase().contains(q) ||
        g.family.toLowerCase().contains(q) ||
        g.commonName.toLowerCase().contains(q);
  }

  String? _normalizedCustom(String raw) {
    final clean = raw.trim().replaceAll(RegExp(r'[^A-Za-z]'), '');
    if (clean.length < 3) return null;
    final cap = '${clean[0].toUpperCase()}${clean.substring(1).toLowerCase()}';
    if (widget.allGenera.any((g) => g.name.toLowerCase() == cap.toLowerCase())) {
      return null;
    }
    return cap;
  }

  @override
  Widget build(BuildContext context) {
    final q = _query.trim().toLowerCase();
    final targetNames = {for (final g in widget.targetGenera) g.name};
    final filteredTarget = [
      for (final g in widget.targetGenera)
        if (_matches(g, q)) g,
    ];
    final filteredOther = [
      for (final g in widget.allGenera)
        if (!targetNames.contains(g.name) && _matches(g, q)) g,
    ];
    final custom = _normalizedCustom(_query);

    return ListView(
      controller: widget.scrollController,
      padding: const EdgeInsets.all(KSpace.s16),
      children: [
        TextField(
          autofocus: true,
          onChanged: (v) => setState(() => _query = v),
          decoration: const InputDecoration(
            hintText: 'Search genus, family or common name (e.g. Criconema)…',
            prefixIcon: Icon(KIcons.search, size: KSize.icon),
          ),
        ),
        const SizedBox(height: KSpace.s16),
        if (filteredTarget.isNotEmpty) ...[
          KListSection(
            header: 'PHILIPPINE TARGET GENERA (${filteredTarget.length})',
            children: [
              for (final g in filteredTarget)
                KListRow(
                  title: g.name,
                  titleWidget: GenusName(g.name, style: context.t.bodyStyle),
                  subtitle: '${g.commonName} · ${g.family}',
                  trailing: g.name == widget.current
                      ? Icon(KIcons.check, color: context.k.primary, size: KSize.icon)
                      : null,
                  chevron: false,
                  onTap: () => Navigator.of(context).pop(g.name),
                ),
            ],
          ),
          const SizedBox(height: KSpace.s16),
        ],
        if (filteredOther.isNotEmpty) ...[
          KListSection(
            header: 'ALL NEMYS 2026 GENERA (${filteredOther.length})',
            footer: 'Accepted plant-parasitic genera across all 14 families.',
            children: [
              for (final g in filteredOther)
                KListRow(
                  title: g.name,
                  titleWidget: GenusName(g.name, style: context.t.bodyStyle),
                  subtitle: '${g.family} · ${g.order}',
                  trailing: g.name == widget.current
                      ? Icon(KIcons.check, color: context.k.primary, size: KSize.icon)
                      : null,
                  chevron: false,
                  onTap: () => Navigator.of(context).pop(g.name),
                ),
            ],
          ),
          const SizedBox(height: KSpace.s16),
        ],
        if (custom != null)
          KListSection(
            header: 'CUSTOM GENUS LABEL',
            children: [
              KListRow(
                title: custom,
                titleWidget: Row(
                  children: [
                    Text('Use ', style: context.t.bodyStyle),
                    GenusName(custom, style: context.t.bodyStyle),
                  ],
                ),
                subtitle: 'Save ground-truth label for a genus outside the bundled list',
                leading: KIcons.plus,
                chevron: false,
                onTap: () => Navigator.of(context).pop(custom),
              ),
            ],
          ),
      ],
    );
  }
}
