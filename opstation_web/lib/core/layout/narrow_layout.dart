import 'package:flutter/material.dart';

/// Phones and small windows. Everything below this width gets the stacked layouts.
const double kNarrowWidth = 720;
bool isNarrowWidth(BuildContext context) => MediaQuery.of(context).size.width < kNarrowWidth;

/// A voucher line: one row on a wide screen, a small card on a phone
/// (account on top, description under it, files / amount along the bottom).
/// Expects the children the voucher screens already build, in their usual order.
Widget voucherLineLayout(bool narrow, List<Widget> kids) {
  if (!narrow) return Row(crossAxisAlignment: CrossAxisAlignment.start, children: kids);
  final num = kids[0];
  final acct = (kids[2] as Expanded).child;
  final desc = (kids[4] as Expanded).child;
  final rest = kids.sublist(5);
  SizedBox? sized(double w) { for (final k in rest) { if (k is SizedBox && k.width == w && k.child != null) return k; } return null; }
  final files = sized(64);
  final amt = sized(130);
  final small = rest.whereType<SizedBox>().where((k) => k.width == 26).toList(); // menu / remove buttons
  return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
    Row(crossAxisAlignment: CrossAxisAlignment.start, children: [num, const SizedBox(width: 8), Expanded(child: acct), ...small]),
    const SizedBox(height: 6),
    Padding(padding: const EdgeInsets.only(left: 28), child: desc),
    const SizedBox(height: 6),
    Padding(
      padding: const EdgeInsets.only(left: 28),
      child: Row(children: [if (files != null) files, const Spacer(), if (amt != null) SizedBox(width: 150, child: amt.child)]),
    ),
  ]);
}

/// The Voucher No / Date / Cash account header: three across on a wide screen,
/// number + date side by side with the account on its own line on a phone.
Widget voucherHeaderLayout(bool narrow, List<Widget> kids) {
  if (!narrow) return Row(children: kids);
  return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
    Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Expanded(child: (kids[0] as SizedBox).child!), const SizedBox(width: 12), Expanded(child: (kids[2] as SizedBox).child!),
    ]),
    const SizedBox(height: 10),
    (kids[4] as Expanded).child,
  ]);
}

/// A row that stacks into a column on a phone (Expanded children lose their flex, 12px gaps become vertical).
Widget rowOrColumn(bool narrow, List<Widget> kids, {CrossAxisAlignment cross = CrossAxisAlignment.start}) {
  if (!narrow) return Row(crossAxisAlignment: cross, children: kids);
  return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
    for (final k in kids)
      if (k is Expanded) k.child else if (k is SizedBox && k.child == null && k.width != null) SizedBox(height: k.width) else k,
  ]);
}

/// A row of controls that scrolls sideways on a phone (spacers are dropped).
Widget rowScrollOnNarrow(bool narrow, List<Widget> kids) {
  if (!narrow) return Row(children: kids);
  return SingleChildScrollView(scrollDirection: Axis.horizontal, child: Row(children: [for (final k in kids) if (k is! Spacer) k]));
}

/// A row that wraps onto more lines on a phone (spacers are dropped).
Widget rowOrWrap(bool narrow, List<Widget> kids) {
  if (!narrow) return Row(children: kids);
  return Wrap(spacing: 8, runSpacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: [for (final k in kids) if (k is! Spacer) k]);
}
