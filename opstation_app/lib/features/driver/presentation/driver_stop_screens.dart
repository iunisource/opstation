import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/database/app_database_provider.dart';
import '../../auth/providers/auth_controller.dart';
import '../../dispatch/models/delivery.dart';
import '../services/delivery_photo_capture_service.dart';
import '../services/pod_photo_setting.dart';
import '../ui/driver_colors.dart';
import '../ui/driver_i18n.dart';
import '../ui/driver_widgets.dart';

/// What the delivered / picked up screen hands back (same data as the old bottom sheet).
class DeliveredResult {
  /// Null for credit stops (no cash was collected).
  final int? cashReceived;
  final List<String> photoPaths;
  const DeliveredResult(
      {required this.cashReceived, this.photoPaths = const []});
}

/// What the not done screen hands back. [reason] is the English text that is saved.
class FailedResult {
  final String reason;
  final List<String> photoPaths;
  const FailedResult({required this.reason, this.photoPaths = const []});
}

/// Opens the camera. [failed] is true when the camera could not be opened (the error is shown as
/// before); a null path with [failed] false means the driver closed the camera without a photo.
Future<({String? path, bool failed})> _capturePhotoEx(BuildContext context,
    WidgetRef ref, String deliveryId, String stopId) async {
  try {
    final p = await ref
        .read(deliveryPhotoCaptureServiceProvider)
        .capture(deliveryId: deliveryId, stopId: stopId);
    return (path: p, failed: false);
  } catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('Camera error: $e')));
    }
    return (path: null, failed: true);
  }
}

Future<String?> _capturePhoto(BuildContext context, WidgetRef ref,
        String deliveryId, String stopId) async =>
    (await _capturePhotoEx(context, ref, deliveryId, stopId)).path;

/// The bottom button of both screens: grey and saying what is missing until ready.
class _ConfirmBar extends StatelessWidget {
  final bool ready;
  final String missingKey; // word key shown while not ready
  final String readyKey;
  final Color readyColor;
  final VoidCallback onConfirm;
  const _ConfirmBar({
    required this.ready,
    required this.missingKey,
    required this.readyKey,
    required this.readyColor,
    required this.onConfirm,
  });

  @override
  Widget build(BuildContext context) {
    DC.sync(context);
    return Material(
      color: DC.card,
      elevation: 8,
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
          child: SizedBox(
            height: 56,
            width: double.infinity,
            child: ElevatedButton(
              onPressed: ready ? onConfirm : null,
              style: ElevatedButton.styleFrom(
                backgroundColor: readyColor,
                foregroundColor: Colors.white,
                disabledBackgroundColor: DC.grey,
                disabledForegroundColor: DC.mute,
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(16)),
              ),
              child: Bi.w(
                ready ? readyKey : missingKey,
                color: ready ? Colors.white : DC.mute,
                urSize: 22,
                enSize: 14,
                align: TextAlign.center,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ScreenTitle extends StatelessWidget {
  final String ur, en;
  const _ScreenTitle(this.ur, this.en);
  @override
  Widget build(BuildContext context) =>
      Bi(ur: ur, en: en, color: Colors.white, urSize: 20, enSize: 12);
}

class _StopHeader extends StatelessWidget {
  final DeliveryStop stop;
  final int number;
  const _StopHeader({required this.stop, required this.number});

  @override
  Widget build(BuildContext context) {
    DC.sync(context);
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
          color: DC.card, borderRadius: BorderRadius.circular(16)),
      child: Row(
        children: [
          Container(
            width: 40,
            height: 40,
            alignment: Alignment.center,
            decoration: BoxDecoration(
                color: stop.isPickup ? DC.purple : DC.blue,
                shape: BoxShape.circle),
            child: Text('$number',
                style: const TextStyle(
                    color: Colors.white,
                    fontSize: 18,
                    fontWeight: FontWeight.w800)),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Ltr(
                  child: Text(stop.customerName,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.w800,
                          color: DC.ink)),
                ),
                if (stop.customerCode.trim().isNotEmpty)
                  LtrText(stop.customerCode,
                      style: TextStyle(fontSize: 13, color: DC.mute)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// A large on-screen keypad: 0-9, 00 and delete.
class _Keypad extends StatelessWidget {
  final ValueChanged<String> onKey; // '0'..'9', '00', 'del'
  final VoidCallback onDone;
  const _Keypad({required this.onKey, required this.onDone});

  @override
  Widget build(BuildContext context) {
    DC.sync(context);
    Widget key(String label, {Widget? child, Color? bg, Color? fg}) => Expanded(
          child: Padding(
            padding: const EdgeInsets.all(4),
            child: SizedBox(
              height: 54,
              child: ElevatedButton(
                onPressed: () {
                  HapticFeedback.selectionClick();
                  onKey(label);
                },
                style: ElevatedButton.styleFrom(
                  backgroundColor: bg ?? DC.card,
                  foregroundColor: fg ?? DC.ink,
                  elevation: 0,
                  padding: EdgeInsets.zero,
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14),
                      side: BorderSide(color: DC.grey, width: 1.5)),
                ),
                child: child ??
                    Text(label,
                        style: const TextStyle(
                            fontSize: 26, fontWeight: FontWeight.w800)),
              ),
            ),
          ),
        );
    Widget row(List<Widget> c) => Row(children: c);
    return Ltr(
        child: Column(
      children: [
        row([key('1'), key('2'), key('3')]),
        row([key('4'), key('5'), key('6')]),
        row([key('7'), key('8'), key('9')]),
        row([
          key('00'),
          key('0'),
          key('del', child: const Icon(Icons.backspace, size: 28)),
        ]),
        Padding(
          padding: const EdgeInsets.all(4),
          child: SizedBox(
            height: 60,
            width: double.infinity,
            child: ElevatedButton(
              onPressed: onDone,
              style: ElevatedButton.styleFrom(
                backgroundColor: DC.green,
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14)),
              ),
              child: const Icon(Icons.check, size: 28),
            ),
          ),
        ),
      ],
    ));
  }
}

// ───────────────────────────── delivered / picked up ─────────────────────────────

class DeliveredScreen extends ConsumerStatefulWidget {
  final DeliveryStop stop;
  final String deliveryId;
  final int number;
  const DeliveredScreen(
      {super.key,
      required this.stop,
      required this.deliveryId,
      required this.number});

  @override
  ConsumerState<DeliveredScreen> createState() => _DeliveredScreenState();
}

class _DeliveredScreenState extends ConsumerState<DeliveredScreen> {
  final List<String> _photos = [];
  bool _photoOptional = false; // company switch; off = the photo is compulsory
  late String _amount; // digits; empty = nothing typed yet
  bool _editing = false;
  bool _fresh = false; // the next digit replaces the amount

  // Cash with an amount of 0 means there is no cash to collect: treated like no payment.
  bool get _isCash =>
      widget.stop.paymentType == PaymentType.cash && widget.stop.amount > 0;
  bool get _isCredit => widget.stop.paymentType == PaymentType.credit;

  @override
  void initState() {
    super.initState();
    _amount = widget.stop.amount.toString();
    _loadPhotoRule();
  }

  Future<void> _loadPhotoRule() async {
    final db = ref.read(appDatabaseProvider);
    final org = ref.read(authControllerProvider).valueOrNull?.organizationId;
    final saved = await PodPhotoSetting.optional(db, org);
    if (mounted) setState(() => _photoOptional = saved);
    // Photo compulsory: the camera opens at once. Closing it without a photo goes back unchanged;
    // when the camera cannot be opened the driver stays here with the same error message as before.
    // Photo optional: the camera does not open by itself.
    if (mounted && !saved && _photos.isEmpty) {
      final r = await _capturePhotoEx(
          context, ref, widget.deliveryId, widget.stop.id);
      if (!mounted) return;
      if (r.path != null) {
        setState(() => _photos.add(r.path!));
      } else if (!r.failed) {
        Navigator.of(context).pop();
        return;
      }
    }
    final fresh = await PodPhotoSetting.fetch(db, org);
    if (fresh != null && mounted) setState(() => _photoOptional = fresh);
  }

  void _key(String k) {
    setState(() {
      if (k == 'del') {
        _fresh = false;
        if (_amount.isNotEmpty)
          _amount = _amount.substring(0, _amount.length - 1);
        return;
      }
      if (_fresh) {
        _amount = '';
        _fresh = false;
      }
      var next = _amount + k;
      next = next.replaceFirst(RegExp(r'^0+(?=\d)'), ''); // no leading zeros
      if (next.length <= 9) _amount = next;
    });
  }

  Future<void> _addPhoto() async {
    final path =
        await _capturePhoto(context, ref, widget.deliveryId, widget.stop.id);
    if (path != null && mounted) setState(() => _photos.add(path));
  }

  bool get _amountOk =>
      !_isCash || _amount.isNotEmpty; // 0 is allowed, empty is not
  bool get _photoOk => _photoOptional || _photos.isNotEmpty;

  @override
  Widget build(BuildContext context) {
    DC.sync(context);
    final stop = widget.stop;
    final amountNow = int.tryParse(_amount) ?? 0;
    final shortBy = _isCash && _amount.isNotEmpty && amountNow < stop.amount
        ? stop.amount - amountNow
        : 0;
    final ready =
        _amountOk && _photoOk && !(_editing && _isCash && _amount.isEmpty);
    return DriverDir(child: Scaffold(
        backgroundColor: DC.bg,
        appBar: AppBar(
          backgroundColor: DC.green,
          foregroundColor: Colors.white,
          toolbarHeight: 58,
          leading: IconButton(
              icon: const Icon(Icons.arrow_back, size: 28),
              onPressed: () => Navigator.of(context).pop()),
          title: stop.isPickup
              ? const _ScreenTitle('مال اٹھا لیا', 'Picked up')
              : const _ScreenTitle('ڈیلیور ہو گیا', 'Delivered'),
        ),
        body: ListView(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
          children: [
            _StopHeader(stop: stop, number: widget.number),
            const SizedBox(height: 14),
            if (_isCash) ...[
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                    color: DC.yellow, borderRadius: BorderRadius.circular(16)),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(children: [
                      const Icon(Icons.payments, size: 30, color: DC.dk),
                      const SizedBox(width: 10),
                      Expanded(
                          child: Bi.w('cashgot',
                              color: DC.dk, urSize: 20, enSize: 13)),
                    ]),
                    const SizedBox(height: 6),
                    SizedBox(
                      width: double.infinity,
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: AlignmentDirectional.centerStart,
                        child: Text(
                          _amount.isEmpty ? 'Rs —' : rs(amountNow),
                          style: const TextStyle(
                              fontSize: 52,
                              fontWeight: FontWeight.w900,
                              color: DC.dk),
                        ),
                      ),
                    ),
                    if (shortBy > 0)
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Row(children: [
                          const Icon(Icons.remove_circle,
                              size: 22, color: DC.red),
                          const SizedBox(width: 8),
                          Flexible(
                              child: Bi.w('short',
                                  color: DC.red, urSize: 18, enSize: 12)),
                          const SizedBox(width: 8),
                          LtrText(rs(shortBy),
                              style: const TextStyle(
                                  fontSize: 22,
                                  fontWeight: FontWeight.w900,
                                  color: DC.red)),
                        ]),
                      ),
                    const SizedBox(height: 12),
                    Row(children: [
                      Expanded(
                        child: SizedBox(
                          height: 60,
                          child: ElevatedButton(
                            onPressed: () => setState(() {
                              _amount = stop.amount.toString();
                              _editing = false;
                            }),
                            style: ElevatedButton.styleFrom(
                              backgroundColor: DC.dk,
                              foregroundColor: Colors.white,
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 6),
                              shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(14)),
                            ),
                            child: Bi.w('full',
                                color: Colors.white,
                                urSize: 18,
                                enSize: 12,
                                align: TextAlign.center),
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: SizedBox(
                          height: 60,
                          child: OutlinedButton(
                            onPressed: () => setState(() {
                              _editing = true;
                              _fresh = true;
                            }),
                            style: OutlinedButton.styleFrom(
                              backgroundColor: DC.card,
                              foregroundColor: DC.dk,
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 6),
                              side: const BorderSide(color: DC.dk, width: 2),
                              shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(14)),
                            ),
                            child: Bi.w('change',
                                color: DC.dk,
                                urSize: 18,
                                enSize: 12,
                                align: TextAlign.center),
                          ),
                        ),
                      ),
                    ]),
                  ],
                ),
              ),
              if (_editing) ...[
                const SizedBox(height: 12),
                _Keypad(
                    onKey: _key,
                    onDone: () => setState(() => _editing = false)),
              ],
            ] else
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                    color: DC.grey, borderRadius: BorderRadius.circular(16)),
                child: Row(children: [
                  Icon(_isCredit ? Icons.menu_book : Icons.money_off,
                      size: 32, color: DC.ink),
                  const SizedBox(width: 12),
                  Expanded(
                      child: Bi.w(_isCredit ? 'credit' : 'nopay',
                          color: DC.ink, urSize: 19, enSize: 13)),
                ]),
              ),
            const SizedBox(height: 18),
            PodPhotoBlock(
                paths: _photos,
                onAdd: _addPhoto,
                onRemove: (i) => setState(() => _photos.removeAt(i))),
          ],
        ),
        bottomNavigationBar: _ConfirmBar(
          ready: ready,
          missingKey: (!_amountOk || (_editing && _isCash && _amount.isEmpty))
              ? 'amountfirst'
              : 'photofirst',
          readyKey: stop.isPickup ? 'confirmpick' : 'confirmdel',
          readyColor: DC.green,
          onConfirm: () {
            final cash = _isCash ? (int.tryParse(_amount) ?? 0) : null;
            Navigator.of(context).pop(DeliveredResult(
                cashReceived: cash, photoPaths: List.unmodifiable(_photos)));
          },
        ),
      ),
    );
  }
}

// ───────────────────────────── not done ─────────────────────────────

class _Reason {
  final String saved; // English text that is saved
  final String key; // word key
  final IconData icon;
  final IconData? badge;
  const _Reason(this.saved, this.key, this.icon, [this.badge]);
}

const _reasons = <_Reason>[
  _Reason('Customer not available', 'r_na', Icons.person_off),
  _Reason('Refused delivery', 'r_refused', Icons.front_hand),
  _Reason('Shop closed', 'r_closed', Icons.storefront, Icons.lock),
  _Reason('Payment not ready', 'r_pay', Icons.payments, Icons.schedule),
  _Reason('Wrong address', 'r_addr', Icons.wrong_location),
  _Reason('Vehicle issue', 'r_veh', Icons.local_shipping, Icons.build),
];

/// The icon a saved failure reason is shown with.
({IconData icon, IconData? badge}) reasonIconFor(String saved) {
  for (final r in _reasons) {
    if (saved == r.saved) return (icon: r.icon, badge: r.badge);
  }
  if (saved.startsWith('Other')) return (icon: Icons.edit, badge: null);
  if (saved == 'Job ended early by driver')
    return (icon: Icons.sports_score, badge: null);
  return (icon: Icons.help, badge: null);
}

class NotDoneScreen extends ConsumerStatefulWidget {
  final DeliveryStop stop;
  final String deliveryId;
  final int number;
  const NotDoneScreen(
      {super.key,
      required this.stop,
      required this.deliveryId,
      required this.number});

  @override
  ConsumerState<NotDoneScreen> createState() => _NotDoneScreenState();
}

class _NotDoneScreenState extends ConsumerState<NotDoneScreen> {
  String? _selected; // saved English text, or 'Other'
  final _otherCtrl = TextEditingController();
  final List<String> _photos = [];

  @override
  void dispose() {
    _otherCtrl.dispose();
    super.dispose();
  }

  Future<void> _addPhoto() async {
    final path =
        await _capturePhoto(context, ref, widget.deliveryId, widget.stop.id);
    if (path != null && mounted) setState(() => _photos.add(path));
  }

  bool get _reasonOk =>
      _selected != null &&
      (_selected != 'Other' || _otherCtrl.text.trim().isNotEmpty);

  Widget _tile(_Reason r) {
    final on = _selected == r.saved;
    return Padding(
      padding: const EdgeInsets.all(5),
      child: Material(
        color: on
            ? (DC.dark ? const Color(0x33C81E1E) : const Color(0xFFFFEBEB))
            : DC.card,
        borderRadius: BorderRadius.circular(16),
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: () {
            setState(() => _selected = r.saved);
            // The camera opens at once; closing it returns here with the reason still chosen.
            if (_photos.isEmpty) _addPhoto();
          },
          child: Container(
            height: 92,
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(16),
              border:
                  Border.all(color: on ? DC.red : DC.grey, width: on ? 3 : 2),
            ),
            child: Stack(
              children: [
                Center(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      BadgedIcon(
                          icon: r.icon,
                          badge: r.badge,
                          size: 30,
                          color: DC.ink,
                          badgeBg: DC.ink),
                      const SizedBox(height: 4),
                      Bi.w(r.key,
                          color: DC.ink,
                          urSize: 16,
                          enSize: 11,
                          align: TextAlign.center),
                    ],
                  ),
                ),
                if (on)
                  const PositionedDirectional(
                      top: 0,
                      end: 0,
                      child: Icon(Icons.check_circle, size: 26, color: DC.red)),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    DC.sync(context);
    final stop = widget.stop;
    final other = _selected == 'Other';
    final ready = _reasonOk && _photos.isNotEmpty;
    final pairs = <Widget>[
      for (var i = 0; i < _reasons.length; i += 2)
        Row(children: [
          Expanded(child: _tile(_reasons[i])),
          Expanded(child: _tile(_reasons[i + 1])),
        ]),
    ];
    return DriverDir(child: Scaffold(
        backgroundColor: DC.bg,
        appBar: AppBar(
          backgroundColor: DC.red,
          foregroundColor: Colors.white,
          toolbarHeight: 58,
          leading: IconButton(
              icon: const Icon(Icons.arrow_back, size: 28),
              onPressed: () => Navigator.of(context).pop()),
          title: const _ScreenTitle('نہیں ہوا', 'Not done'),
        ),
        body: ListView(
          padding: const EdgeInsets.fromLTRB(11, 16, 11, 24),
          children: [
            Padding(
                padding: const EdgeInsets.symmetric(horizontal: 5),
                child: _StopHeader(stop: stop, number: widget.number)),
            const SizedBox(height: 14),
            Padding(
                padding: const EdgeInsets.symmetric(horizontal: 5),
                child: Bi.w('why', color: DC.ink, urSize: 22, enSize: 14)),
            const SizedBox(height: 4),
            ...pairs,
            // "Other" takes the full width.
            Padding(
              padding: const EdgeInsets.all(5),
              child: Material(
                color: other
                    ? (DC.dark
                        ? const Color(0x33C81E1E)
                        : const Color(0xFFFFEBEB))
                    : DC.card,
                borderRadius: BorderRadius.circular(16),
                child: InkWell(
                  borderRadius: BorderRadius.circular(16),
                  onTap: () => setState(() => _selected = 'Other'),
                  child: Container(
                    height: 62,
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(
                          color: other ? DC.red : DC.grey,
                          width: other ? 3 : 2),
                    ),
                    child: Row(children: [
                      Icon(Icons.edit, size: 36, color: DC.ink),
                      const SizedBox(width: 14),
                      Expanded(
                          child: Bi.w('r_other',
                              color: DC.ink, urSize: 19, enSize: 12)),
                      if (other)
                        const Icon(Icons.check_circle, size: 28, color: DC.red),
                    ]),
                  ),
                ),
              ),
            ),
            if (other)
              Padding(
                padding: const EdgeInsets.fromLTRB(5, 2, 5, 6),
                child: TextField(
                  controller: _otherCtrl,
                  autofocus: true,
                  maxLines: 3,
                  minLines: 2,
                  onChanged: (_) => setState(() {}),
                  style: const TextStyle(fontSize: 18),
                  decoration: InputDecoration(
                    hintText: '${urWord('describe')} / ${enWord('describe')}',
                    filled: true,
                    fillColor: DC.card,
                    border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(14)),
                  ),
                ),
              ),
            const SizedBox(height: 12),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 5),
              child: PodPhotoBlock(
                  paths: _photos,
                  onAdd: _addPhoto,
                  onRemove: (i) => setState(() => _photos.removeAt(i))),
            ),
          ],
        ),
        bottomNavigationBar: _ConfirmBar(
          ready: ready,
          missingKey: !_reasonOk ? 'reasonfirst' : 'photofirst',
          readyKey: 'confirmnot',
          readyColor: DC.red,
          onConfirm: () {
            // The reason is saved exactly as before: the English text, "Other: ..." for a note.
            final reason = _selected == 'Other'
                ? 'Other: ${_otherCtrl.text.trim()}'
                : _selected!;
            Navigator.of(context).pop(FailedResult(
                reason: reason, photoPaths: List.unmodifiable(_photos)));
          },
        ),
      ),
    );
  }
}

// ───────────────────────────── saved confirmation ─────────────────────────────

enum SavedKind { delivered, pickedUp, notDone }

/// Full-screen green or red confirmation after a stop is saved (about 1.2 seconds), with the
/// cash taken if any. Tap to close at once.
class StopSavedScreen extends StatefulWidget {
  final SavedKind kind;
  final int? cash;
  const StopSavedScreen({super.key, required this.kind, this.cash});

  @override
  State<StopSavedScreen> createState() => _StopSavedScreenState();
}

class _StopSavedScreenState extends State<StopSavedScreen> {
  Timer? _t;

  @override
  void initState() {
    super.initState();
    _t = Timer(const Duration(milliseconds: 1200), () {
      if (mounted) Navigator.of(context).maybePop();
    });
  }

  @override
  void dispose() {
    _t?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    DC.sync(context);
    final bad = widget.kind == SavedKind.notDone;
    final bg = bad ? DC.red : DC.green;
    final word = switch (widget.kind) {
      SavedKind.delivered => 'delivered',
      SavedKind.pickedUp => 'pickedup',
      SavedKind.notDone => 'notdone',
    };
    final badge = switch (widget.kind) {
      SavedKind.delivered => GoodsBadge.delivered,
      SavedKind.pickedUp => GoodsBadge.pickup,
      SavedKind.notDone => GoodsBadge.notDone,
    };
    final cash = widget.cash ?? 0;
    return DriverDir(child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => Navigator.of(context).maybePop(),
        child: Scaffold(
          backgroundColor: bg,
          body: SafeArea(
            child: Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    GoodsIcon(
                        badge: badge,
                        size: 96,
                        color: Colors.white,
                        onDark: true),
                    const SizedBox(height: 20),
                    Bi.w(word,
                        color: Colors.white,
                        urSize: 34,
                        enSize: 18,
                        align: TextAlign.center),
                    if (!bad && cash > 0) ...[
                      const SizedBox(height: 18),
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 22, vertical: 12),
                        decoration: BoxDecoration(
                            color: DC.yellow,
                            borderRadius: BorderRadius.circular(16)),
                        child: Row(mainAxisSize: MainAxisSize.min, children: [
                          const Icon(Icons.payments, size: 32, color: DC.dk),
                          const SizedBox(width: 10),
                          LtrText(rs(cash),
                              style: const TextStyle(
                                  fontSize: 34,
                                  fontWeight: FontWeight.w900,
                                  color: DC.dk)),
                        ]),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// A route with no slide animation when the phone's "reduce motion" setting is on.
Route<T> savedRoute<T>(BuildContext context, Widget page) {
  final reduce = MediaQuery.of(context).disableAnimations;
  return PageRouteBuilder<T>(
    opaque: true,
    transitionDuration:
        reduce ? Duration.zero : const Duration(milliseconds: 150),
    reverseTransitionDuration:
        reduce ? Duration.zero : const Duration(milliseconds: 150),
    pageBuilder: (_, __, ___) => page,
    transitionsBuilder: (_, anim, __, child) =>
        reduce ? child : FadeTransition(opacity: anim, child: child),
  );
}

/// A short full-screen message in one colour with a big icon and a word (about [ms] milliseconds;
/// tap to close at once). Used for "order changed" (blue) and "new job arrived" (blue, truck).
class FlashScreen extends StatefulWidget {
  final Color bg;
  final IconData icon;
  final String wordKey;
  final int ms;
  const FlashScreen(
      {super.key,
      required this.bg,
      required this.icon,
      required this.wordKey,
      this.ms = 1200});

  @override
  State<FlashScreen> createState() => _FlashScreenState();
}

class _FlashScreenState extends State<FlashScreen> {
  Timer? _t;

  @override
  void initState() {
    super.initState();
    _t = Timer(Duration(milliseconds: widget.ms), () {
      if (mounted) Navigator.of(context).maybePop();
    });
  }

  @override
  void dispose() {
    _t?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    DC.sync(context);
    return DriverDir(child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => Navigator.of(context).maybePop(),
        child: Scaffold(
          backgroundColor: widget.bg,
          body: SafeArea(
            child: Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(widget.icon, size: 96, color: Colors.white),
                    const SizedBox(height: 20),
                    Bi.w(widget.wordKey,
                        color: Colors.white,
                        urSize: 34,
                        enSize: 18,
                        align: TextAlign.center),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
