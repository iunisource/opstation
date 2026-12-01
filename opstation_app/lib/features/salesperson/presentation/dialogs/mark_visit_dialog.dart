import 'dart:io';

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart';

import '../../../../core/utils/receipt_books.dart';
import '../../../../core/utils/paperless_receipts.dart';
import '../../../auth/providers/auth_controller.dart';
import '../widgets/receipt_book_hint.dart';
import '../../../../core/services/device_gps_service.dart';
import '../../../../core/services/sound_controller.dart';
import '../../../../core/photo/photo_stamp.dart';
import '../../../../core/theme/app_colors.dart';
import '../../../../core/utils/customer_locations.dart';
import '../../../../core/database/app_database_provider.dart';
import '../../models/customer.dart';
import '../../models/trip.dart';
import '../../providers/mock_gps_service.dart';
import '../../providers/trip_controller.dart';

class MarkVisitDialog extends ConsumerStatefulWidget {
  final Customer customer;
  /// The stop already has a payment: this records ANOTHER payment (own CR#,
  /// amount, time and GPS) as a new line — nothing earlier is changed.
  final bool addPayment;
  const MarkVisitDialog({super.key, required this.customer, this.addPayment = false});

  @override
  ConsumerState<MarkVisitDialog> createState() => _MarkVisitDialogState();
}

class _MarkVisitDialogState extends ConsumerState<MarkVisitDialog> {
  final _amountCtrl = TextEditingController();
  final _crCtrl = TextEditingController();
  final _notesCtrl = TextEditingController();
  final List<String> _photos = [];

  bool _submitting = false;
  String? _errorText;
  String? _auto; // Go Paperless: the receipt number issued by the app (null = type the paper CR#)

  SimulatedFix? _deviceFix;
  bool _fetchingDeviceFix = false;
  // Last GPS outcome — used to block marking when device location is off or
  // permission is denied (enforced in _submit). Null until the first fetch.
  GpsOutcome? _lastGpsOutcome;

  @override
  void initState() {
    super.initState();
    _prefillReceipt();
    _initPaperless();
    CustomerLocations.ensureLoaded(ref.read(appDatabaseProvider)).then((_) {
      if (mounted) setState(() {});
    });
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      await _refreshDeviceFix();
      _startGpsPolling();
    });
  }


  /// Go Paperless: show the app-issued receipt number instead of asking for the
  /// paper slip number. Works from the copy kept on the phone; tops up online.
  Future<void> _initPaperless() async {
    final db = ref.read(appDatabaseProvider);
    await PaperlessReceipts.ensureLoaded(db);
    if (!mounted) return;
    _applyAuto();
    final org = ref.read(orgIdProvider);
    final uid = ref.read(authControllerProvider).valueOrNull?.id;
    if (org != null && uid != null) {
      await PaperlessReceipts.refresh(db, org, uid);
      if (mounted) _applyAuto();
    }
  }

  void _applyAuto() {
    final a = PaperlessReceipts.peek();
    setState(() {
      // Switching to the auto number: drop any guessed paper CR# that was pre-filled.
      if (a != null && _auto == null) _crCtrl.clear();
      _auto = a;
    });
  }

  /// What is saved as the visit's receipt: "CR-AH-0043" or "CR-AH-0043 | <paper ref>".
  String? _receiptForSave(int amount) {
    final manual = _crCtrl.text.trim();
    if (_auto != null && amount > 0) return manual.isEmpty ? _auto : '$_auto | $manual';
    return manual.isEmpty ? null : manual;
  }

  Widget _autoReceiptBox() => Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: AppColors.primary.withOpacity(0.08),
          border: Border.all(color: AppColors.primary.withOpacity(0.35)),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Row(children: [
          const Icon(Icons.receipt_long_outlined, size: 20),
          const SizedBox(width: 10),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('Receipt no. (issued by the app)', style: TextStyle(fontSize: 11)),
              Text(_auto ?? '', style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800, letterSpacing: 0.5)),
            ]),
          ),
          const Icon(Icons.lock_outline, size: 15),
          const SizedBox(width: 4),
          const Text('auto', style: TextStyle(fontSize: 11)),
        ]),
      );

  /// Pre-fill CR# with the next number in sequence — the highest numeric
  /// receipt this salesperson has entered today (across the active trip and
  /// any trips already closed today) plus one. Fully editable: a new receipt
  /// book or a non-sequential slip can be typed over. When nothing has been
  /// entered yet (fresh book / first collection of the day) the field is left
  /// blank so we never invent a starting number. This makes a skipped receipt
  /// obvious the moment the next one is auto-filled.
  void _prefillReceipt() {
    // Receipt books ON: the next free slip of the salesperson's book is filled
    // in by ReceiptBookHint instead.
    if (ReceiptBooks.on || PaperlessReceipts.on) return;
    final s = ref.read(tripControllerProvider).valueOrNull;
    if (s == null) return;
    // Letters kept: last "B-1234" → "B-1235" (SQL 487 lettered books).
    final seen = <(DateTime, String)>[];
    void scan(Iterable<Visit> visits) {
      for (final v in visits) {
        // Only visits where money was collected used up a slip.
        if (v.amount <= 0) continue;
        final r = v.receiptNumber;
        if (r == null || r.trim().isEmpty) continue;
        seen.add((v.timestamp, r));
      }
    }

    if (s.active != null) scan(s.active!.visits);
    for (final t in s.completedToday) {
      scan(t.visits);
    }
    final next = nextReceiptAfter(seen);
    if (next != null) _crCtrl.text = next;
  }

  /// A subtle "+" in the CR# box: adds the next slip in sequence (101 → 101, 102).
  /// Slips that are not in sequence are typed by hand.
  void _addNextSlip() {
    final typed = _crCtrl.text.trim();
    final next = receiptWithNextSlip(typed, localUsed: ref.read(tripControllerProvider.notifier).localReceiptSlips());
    if (next == null) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(typed.isEmpty
              ? 'Type the first receipt number, then tap + to add the next one.'
              : 'No more slips left after this one in your book.')));
      return;
    }
    _crCtrl.value = TextEditingValue(text: next, selection: TextSelection.collapsed(offset: next.length));
  }

  Widget _addSlipButton() => IconButton(
        icon: const Icon(Icons.add_circle_outline, size: 20),
        color: Theme.of(context).hintColor,
        tooltip: 'Add the next slip',
        visualDensity: VisualDensity.compact,
        onPressed: _addNextSlip,
      );

  @override
  void dispose() {
    _amountCtrl.dispose();
    _crCtrl.dispose();
    _notesCtrl.dispose();
    _gpsPoll?.cancel();
    super.dispose();
  }

  Timer? _gpsPoll;

  /// A GPS fix arrives coarse and sharpens over several seconds — the first
  /// reading indoors can be 100m+ wide, which is why reps standing inside a shop
  /// were being marked "outside range". A single shot at dialog-open captured
  /// that first bad fix and kept it. So poll: every 2s we take a fresh fix and
  /// keep the BEST one seen, and the health bar shows the rep whether to wait a
  /// moment or go ahead. Polling stops once the fix is good enough to be useless
  /// to improve further, or when the sheet closes.
  Future<void> _refreshDeviceFix({bool silent = false}) async {
    if (_fetchingDeviceFix) return;
    if (!silent) {
      setState(() {
        _fetchingDeviceFix = true;
        _deviceFix = null;
      });
    } else {
      _fetchingDeviceFix = true;
    }
    final gps = ref.read(deviceGpsServiceProvider);
    final result = await gps.getFixResult();
    final fix = result.fix;
    if (!mounted) return;
    setState(() {
      _lastGpsOutcome = result.outcome;
      final next = fix == null
          ? const SimulatedFix.unavailable()
          : SimulatedFix(lat: fix.lat, lng: fix.lng, accuracyMeters: fix.accuracy);
      // Keep whichever fix is tighter — a later reading is not automatically
      // a better one.
      final cur = _deviceFix;
      final curAcc = (cur != null && cur.available) ? (cur.accuracyMeters ?? 9999) : 9999;
      final nextAcc = next.available ? (next.accuracyMeters ?? 9999) : 9999;
      _deviceFix = (cur == null || !cur.available || nextAcc < curAcc) ? next : cur;
      _fetchingDeviceFix = false;
    });
  }

  void _startGpsPolling() {
    _gpsPoll?.cancel();
    _gpsPoll = Timer.periodic(const Duration(seconds: 2), (t) async {
      if (!mounted) { t.cancel(); return; }
      final f = _deviceFix;
      final acc = (f != null && f.available) ? (f.accuracyMeters ?? 9999) : 9999;
      // Good enough — no point burning battery chasing decimetres.
      if (acc <= 15) { t.cancel(); return; }
      if (t.tick > 20) { t.cancel(); return; }   // give up after ~40s
      await _refreshDeviceFix(silent: true);
    });
  }

  SimulatedFix get _currentFix => _deviceFix ?? const SimulatedFix.unavailable();

  /// Nearest of the customer's locations (Main + extra ones).
  NearestLocation? get _nearest {
    final fix = _currentFix;
    if (!fix.available || fix.lat == null || fix.lng == null) return null;
    final c = widget.customer;
    return CustomerLocations.nearest(c.id, c.latitude, c.longitude, fix.lat!, fix.lng!);
  }

  double? get _distance => _nearest?.distanceMeters;

  bool get _hasAnyLocation => CustomerLocations.hasAny(
      widget.customer.id, widget.customer.latitude, widget.customer.longitude);

  Future<void> _pickPhoto() async {
    if (_photos.length >= 5) return;
    try {
      final picker = ImagePicker();
      final picked = await picker.pickImage(
        source: ImageSource.camera,
        imageQuality: 80,
        maxWidth: 1920,
      );
      if (picked != null && mounted) {
        await _stampPhoto(picked.path);
        if (mounted) setState(() => _photos.add(picked.path));
      }
    } catch (e) {
      if (mounted) setState(() => _errorText = 'Could not open camera. Check permissions.');
    }
  }

  /// Burns the coordinates and time into the picture: the GPS point this visit is
  /// being marked at (the one on screen), else a quick fresh reading. A picture taken
  /// with no GPS at all is kept as it is.
  Future<void> _stampPhoto(String path) async {
    double? lat, lng;
    final f = _currentFix;
    if (f.available && f.lat != null && f.lng != null) {
      lat = f.lat;
      lng = f.lng;
    } else {
      try {
        final r = await ref.read(deviceGpsServiceProvider).getFixResult(timeout: const Duration(seconds: 6));
        lat = r.fix?.lat;
        lng = r.fix?.lng;
      } catch (_) {}
    }
    if (lat != null && lng != null) await PhotoStamp.stampFile(path, lat: lat, lng: lng);
  }

  Future<void> _submit() async {
    final amountText = _amountCtrl.text.trim();
    final amount = amountText.isEmpty ? 0 : (int.tryParse(amountText) ?? -1);
    if (amount < 0) { setState(() => _errorText = 'Amount must be a valid number.'); return; }
    if (widget.addPayment && amount <= 0) { setState(() => _errorText = 'Enter the amount of this payment.'); return; }
    if (amount > 0 && _auto == null && _crCtrl.text.trim().isEmpty) {
      setState(() => _errorText = 'Receipt number is required when amount > 0.');
      return;
    }
    setState(() { _submitting = true; _errorText = null; });

    // Enforce location before allowing a mark. Blocks only the bypass cases —
    // device location OFF, or permission denied/blocked. A weak-signal timeout
    // (permission granted + location on, but no fix yet) is allowed through so
    // reps inside dense buildings aren't stuck. Re-checks live so a rep can't
    // grant, open the dialog, then toggle location off before submitting.
    // Coordinates are mandatory (any accuracy): high fix → coarse fix →
    // last-known (≤5 min). No reading at all → the visit is not saved.
    final polled = _currentFix;
    final gate = (polled.available && polled.lat != null && polled.lng != null)
        ? await ref.read(deviceGpsServiceProvider).getFixResult(timeout: const Duration(seconds: 8))
        : await ref.read(deviceGpsServiceProvider).getFixMandatory();
    if (!mounted) return;
    _lastGpsOutcome = gate.outcome;
    if (gate.outcome == GpsOutcome.serviceDisabled) {
      setState(() {
        _submitting = false;
        _errorText =
            'Turn on your device location (GPS) to mark a visit, then try again.';
      });
      return;
    }
    if (gate.outcome == GpsOutcome.permissionBlocked) {
      setState(() {
        _submitting = false;
        _errorText =
            'Location permission is blocked. Enable it for Opstation in your phone Settings, then try again.';
      });
      return;
    }
    if (gate.outcome == GpsOutcome.permissionDenied) {
      setState(() {
        _submitting = false;
        _errorText =
            'Location permission is required to mark a visit. Please allow it and try again.';
      });
      return;
    }

    // Prefer the freshly-captured gate fix if it's better/available; otherwise
    // keep whatever the polling settled on.
    final fix = gate.fix != null
        ? SimulatedFix(
            lat: gate.fix!.lat,
            lng: gate.fix!.lng,
            accuracyMeters: gate.fix!.accuracy)
        : _currentFix;
    if (fix.lat == null || fix.lng == null) {
      setState(() {
        _submitting = false;
        _errorText = 'GPS is not responding, so the visit was not saved. '
            'Step outside or near a window for a few seconds, then tap the button again.';
      });
      return;
    }
    try {
      await ref.read(tripControllerProvider.notifier).markVisit(
        customer: widget.customer,
        capturedLat: fix.lat,
        capturedLng: fix.lng,
        accuracyMeters: fix.accuracyMeters,
        amount: amount,
        receiptNumber: _receiptForSave(amount),
        notes: _notesCtrl.text.trim().isEmpty ? null : _notesCtrl.text.trim(),
        photoPaths: List.unmodifiable(_photos),
      );
      if (_auto != null && amount > 0) await PaperlessReceipts.consume(ref.read(appDatabaseProvider), _auto!);
      ref.read(soundControllerProvider.notifier).play(AppSound.visitMarked);
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      setState(() {
        _submitting = false;
        _errorText = e
            .toString()
            .replaceFirst('Exception: ', '')
            .replaceFirst('Invalid argument(s): ', '');
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final fix = _currentFix;
    final distance = _distance;
    final tripState = ref.watch(tripControllerProvider).valueOrNull;
    final radius = tripState?.geofenceRadiusMeters ?? 100;
    final inRange = distance != null && distance <= radius;
    final hasLocation = _hasAnyLocation;
    final atName = _nearest?.name;

    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
      child: SafeArea(
        top: false,
        child: DraggableScrollableSheet(
          initialChildSize: 0.95,
          minChildSize: 0.5,
          maxChildSize: 0.95,
          expand: false,
          builder: (context, scrollController) {
            return Column(
              children: [
                Container(
                  width: 40, height: 4,
                  margin: const EdgeInsets.symmetric(vertical: 10),
                  decoration: BoxDecoration(
                    color: AppColors.borderLight,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                Expanded(
                  child: ListView(
                    controller: scrollController,
                    padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
                    children: [
                      // Header
                      Row(
                        children: [
                          Container(
                            width: 40, height: 40,
                            decoration: BoxDecoration(
                              color: AppColors.primaryLight,
                              borderRadius: BorderRadius.circular(10),
                            ),
                            alignment: Alignment.center,
                            child: const Icon(Icons.location_on_outlined, color: AppColors.primary),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(widget.addPayment ? 'Add payment' : 'Mark visit',
                                    style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w700)),
                                Text(widget.customer.shopName,
                                    style: TextStyle(
                                      color: Theme.of(context).textTheme.bodyMedium?.color?.withOpacity(0.65),
                                    ),
                                    overflow: TextOverflow.ellipsis),
                              ],
                            ),
                          ),
                          IconButton(
                            onPressed: _fetchingDeviceFix ? null : _refreshDeviceFix,
                            icon: _fetchingDeviceFix
                                ? const SizedBox(width: 18, height: 18,
                                    child: CircularProgressIndicator(strokeWidth: 2))
                                : const Icon(Icons.my_location, color: AppColors.primary),
                            tooltip: 'Refresh GPS',
                          ),
                        ],
                      ),
                      const SizedBox(height: 16),

                      // GPS Banner
                      if (_fetchingDeviceFix)
                        Container(
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: AppColors.primaryLight,
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: const Row(children: [
                            SizedBox(width: 14, height: 14,
                                child: CircularProgressIndicator(strokeWidth: 2)),
                            SizedBox(width: 10),
                            Text('Fetching GPS location...',
                                style: TextStyle(color: AppColors.primaryDark,
                                    fontSize: 13, fontWeight: FontWeight.w500)),
                          ]),
                        )
                      else
                        _LocationHealthBar(
                          fix: fix,
                          distance: distance,
                          radius: radius,
                          hasLocation: hasLocation,
                          placeName: atName,
                          searching: _fetchingDeviceFix || (_gpsPoll?.isActive ?? false),
                          onRetry: _refreshDeviceFix,
                        ),
                      const SizedBox(height: 16),

                      // Amount
                      TextField(
                        controller: _amountCtrl,
                        keyboardType: TextInputType.number,
                        inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                        decoration: const InputDecoration(
                          hintText: 'Collection amount (Rs)',
                          prefixIcon: Icon(Icons.payments_outlined),
                        ),
                      ),
                      const SizedBox(height: 10),
                      if (_auto != null) ...[
                        _autoReceiptBox(),
                        const SizedBox(height: 10),
                      ],
                      TextField(
                        controller: _crCtrl,
                        decoration: InputDecoration(
                          hintText: _auto != null
                              ? 'Manual CR ref (paper slip, optional)'
                              : 'CR# (only when amount is collected)',
                          helperText: _auto != null
                              ? null
                              : 'Not saved when nothing is collected — the slip stays for the next collection.',
                          prefixIcon: Icon(_auto != null ? Icons.edit_note_outlined : Icons.receipt_long_outlined),
                          suffixIcon: _auto != null ? null : _addSlipButton(),
                        ),
                      ),
                      if (_auto == null) ReceiptBookHint(crCtrl: _crCtrl),
                      const SizedBox(height: 10),
                      TextField(
                        controller: _notesCtrl,
                        maxLines: 2,
                        decoration: const InputDecoration(
                          hintText: 'Notes (optional)',
                          prefixIcon: Icon(Icons.notes),
                        ),
                      ),
                      const SizedBox(height: 16),

                      // Photos
                      Row(children: [
                        const Icon(Icons.photo_camera_outlined,
                            size: 16, color: AppColors.textSecondaryLight),
                        const SizedBox(width: 6),
                        Text('Photos (optional) ${_photos.length}/5',
                            style: const TextStyle(
                                color: AppColors.textSecondaryLight, fontSize: 13)),
                      ]),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 10, runSpacing: 10,
                        children: [
                          for (int i = 0; i < _photos.length; i++)
                            _PhotoThumb(
                              path: _photos[i],
                              onRemove: () => setState(() => _photos.removeAt(i)),
                            ),
                          if (_photos.length < 5)
                            _AddPhotoTile(onTap: _pickPhoto),
                        ],
                      ),
                      const SizedBox(height: 20),

                      if (_errorText != null) ...[
                        Container(
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: AppColors.dangerLight,
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Row(children: [
                            const Icon(Icons.error_outline, color: AppColors.dangerDark, size: 18),
                            const SizedBox(width: 8),
                            Expanded(child: Text(_errorText!,
                                style: const TextStyle(color: AppColors.dangerDark, fontSize: 13))),
                          ]),
                        ),
                        const SizedBox(height: 12),
                      ],

                      Row(children: [
                        Expanded(
                          child: OutlinedButton(
                            onPressed: _submitting ? null : () => Navigator.of(context).pop(false),
                            child: const Text('Cancel'),
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          flex: 2,
                          // Green and gently pulsing when the fix is good and the
                          // rep is inside the fence — a positive cue that this
                          // visit will verify. Amber otherwise: still tappable
                          // (never block a rep standing in a shop), just honest
                          // that it will record as unverified.
                          child: _PulsingButton(
                            active: inRange && hasLocation && !_submitting,
                            child: ElevatedButton.icon(
                              onPressed: _submitting ? null : _submit,
                              icon: _submitting
                                  ? const SizedBox(width: 16, height: 16,
                                      child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                                  : const Icon(Icons.check_circle_outline, size: 18),
                              label: Text(widget.addPayment ? 'Save payment' : 'Mark visit'),
                              style: ElevatedButton.styleFrom(
                                backgroundColor: inRange && hasLocation
                                    ? AppColors.success : AppColors.warningDark,
                              ),
                            ),
                          ),
                        ),
                      ]),
                    ],
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}

class _PhotoThumb extends StatelessWidget {
  final String path;
  final VoidCallback onRemove;
  const _PhotoThumb({required this.path, required this.onRemove});

  @override
  Widget build(BuildContext context) {
    return Stack(children: [
      Container(
        width: 64, height: 64,
        decoration: BoxDecoration(borderRadius: BorderRadius.circular(10)),
        clipBehavior: Clip.hardEdge,
        child: Image.file(File(path), fit: BoxFit.cover,
            errorBuilder: (_, __, ___) => Container(
              color: AppColors.primaryLight,
              child: const Icon(Icons.image, color: AppColors.primary),
            )),
      ),
      Positioned(
        top: -4, right: -4,
        child: InkWell(
          onTap: onRemove,
          child: Container(
            padding: const EdgeInsets.all(4),
            decoration: const BoxDecoration(color: AppColors.dangerDark, shape: BoxShape.circle),
            child: const Icon(Icons.close, size: 12, color: Colors.white),
          ),
        ),
      ),
    ]);
  }
}

class _AddPhotoTile extends StatelessWidget {
  final VoidCallback onTap;
  const _AddPhotoTile({required this.onTap});

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(10),
      child: Container(
        width: 64, height: 64,
        decoration: BoxDecoration(
          color: AppColors.primaryLight,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: AppColors.primary.withOpacity(0.3)),
        ),
        alignment: Alignment.center,
        child: const Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.add_a_photo_outlined, color: AppColors.primary, size: 20),
            SizedBox(height: 2),
            Text('Add', style: TextStyle(color: AppColors.primary,
                fontSize: 10, fontWeight: FontWeight.w600)),
          ],
        ),
      ),
    );
  }
}

/// Live GPS quality, so a rep knows whether to wait two seconds or go ahead.
///
/// Marking is never blocked — the rep is standing in the shop and knows it. But
/// a fix that is still 90m wide will record the visit as "outside range" through
/// no fault of theirs, and today they had no way to see that coming. This shows
/// the accuracy sharpening in real time, exactly like WhatsApp's location screen.
class _LocationHealthBar extends StatelessWidget {
  final SimulatedFix fix;
  final double? distance;
  final double radius;
  final bool hasLocation;
  /// Nearest extra location ("Godown" …); null = the shop's main location.
  final String? placeName;
  final bool searching;
  final VoidCallback onRetry;

  const _LocationHealthBar({
    required this.fix,
    required this.distance,
    required this.radius,
    required this.hasLocation,
    this.placeName,
    required this.searching,
    required this.onRetry,
  });

  @override
  Widget build(BuildContext context) {
    // No coordinates stored against the shop. This is a data problem, not a
    // signal problem — waiting will not help, and the visit will always record
    // as unverified. The rep should know that is not their fault, and someone
    // should fix the customer record.
    if (!hasLocation) {
      return Container(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
        decoration: BoxDecoration(
          color: AppColors.warningDark.withValues(alpha: 0.07),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: AppColors.warningDark.withValues(alpha: 0.30)),
        ),
        child: Row(children: [
          const Icon(Icons.location_off_outlined, size: 16, color: AppColors.warningDark),
          const SizedBox(width: 8),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('No location saved for this shop',
                  style: TextStyle(
                      fontSize: 12.5, fontWeight: FontWeight.w700,
                      color: AppColors.warningDark)),
              const SizedBox(height: 2),
              Text('The visit will be recorded, but cannot be location-verified.',
                  style: TextStyle(
                      fontSize: 11.5,
                      color: AppColors.warningDark.withValues(alpha: 0.85))),
            ]),
          ),
        ]),
      );
    }

    final acc = fix.available ? fix.accuracyMeters : null;

    // GPS strength — shown small, as a reference only.
    final Color gpsTone;
    final String gpsLabel;
    if (acc == null) {
      gpsTone = AppColors.textSecondaryLight;
      gpsLabel = searching ? 'Finding your location…' : 'Location unavailable';
    } else if (acc <= 20) {
      gpsTone = AppColors.success;
      gpsLabel = 'GPS strong';
    } else if (acc <= 50) {
      gpsTone = AppColors.warningDark;
      gpsLabel = searching ? 'GPS fair — improving' : 'GPS fair';
    } else {
      gpsTone = AppColors.dangerDark;
      gpsLabel = searching ? 'GPS weak — improving' : 'GPS weak';
    }

    // The main line and the bar follow what decides the visit: is the rep
    // inside the shop's fence? Green when inside, whatever the GPS strength —
    // a "fair" signal that is still inside the fence used to look orange and
    // confused the team.
    final inRange = distance != null && distance! <= radius;
    final place = (placeName ?? '').isEmpty ? 'shop' : 'shop ($placeName)';
    final Color tone = distance == null
        ? AppColors.textSecondaryLight
        : inRange ? AppColors.success : AppColors.warningDark;
    final double bar = distance == null
        ? 0.08
        : inRange ? 1.0 : (radius / distance!).clamp(0.08, 0.95).toDouble();
    final String main = distance == null
        ? (searching ? 'Checking distance to the shop…' : 'Distance to the shop not known')
        : inRange
            ? '${distance!.round()} m from the $place — inside the ${radius.round()} m fence'
            : '${distance!.round()} m from the $place — outside the ${radius.round()} m fence';

    return Container(
      padding: const EdgeInsets.fromLTRB(12, 9, 12, 12),
      decoration: BoxDecoration(
        color: tone.withValues(alpha: 0.06),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: tone.withValues(alpha: 0.30)),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        // Reference line: GPS strength.
        Row(children: [
          if (searching)
            SizedBox(
              width: 11, height: 11,
              child: CircularProgressIndicator(strokeWidth: 1.6, color: gpsTone),
            )
          else
            Icon(
              acc == null ? Icons.location_disabled
                : acc <= 20 ? Icons.gps_fixed
                : Icons.gps_not_fixed,
              size: 13, color: gpsTone,
            ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(acc == null ? gpsLabel : '$gpsLabel  ·  ±${acc.round()} m',
                style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: gpsTone)),
          ),
          if (!searching)
            InkWell(
              onTap: onRetry,
              child: const Padding(
                padding: EdgeInsets.only(left: 8),
                child: Icon(Icons.refresh, size: 16, color: AppColors.textSecondaryLight),
              ),
            ),
        ]),
        const SizedBox(height: 7),
        // Main line: inside / outside the fence.
        Row(children: [
          Icon(distance == null ? Icons.near_me_outlined
                : inRange ? Icons.check_circle : Icons.error_outline,
              size: 15, color: tone),
          const SizedBox(width: 6),
          Expanded(
            child: Text(main,
                style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: tone)),
          ),
        ]),
        const SizedBox(height: 8),
        ClipRRect(
          borderRadius: BorderRadius.circular(3),
          child: TweenAnimationBuilder<double>(
            tween: Tween(begin: 0, end: bar),
            duration: const Duration(milliseconds: 400),
            builder: (_, v, __) => LinearProgressIndicator(
              value: v,
              minHeight: 5,
              backgroundColor: AppColors.borderLight,
              valueColor: AlwaysStoppedAnimation(tone),
            ),
          ),
        ),
      ]),
    );
  }
}

/// A soft pulse behind the primary action when the fix is good — a cue the rep
/// can read from across a shop counter, without a jarring blink.
class _PulsingButton extends StatefulWidget {
  final bool active;
  final Widget child;
  const _PulsingButton({required this.active, required this.child});

  @override
  State<_PulsingButton> createState() => _PulsingButtonState();
}

class _PulsingButtonState extends State<_PulsingButton>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1100),
  )..repeat(reverse: true);

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.active) return widget.child;
    return AnimatedBuilder(
      animation: _c,
      builder: (_, child) => DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(12),
          boxShadow: [
            BoxShadow(
              color: AppColors.success.withValues(alpha: 0.20 + 0.28 * _c.value),
              blurRadius: 10 + 12 * _c.value,
              spreadRadius: 1 + 2 * _c.value,
            ),
          ],
        ),
        child: child,
      ),
      child: widget.child,
    );
  }
}
