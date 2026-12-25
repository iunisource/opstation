part of 'delivery_execution_screen.dart';

/// Change order: the driver drags the stops still to do into the order he wants.
/// Finished stops are locked at the top (a tick or a cross). Pending stops have a large drag handle
/// on the right; dragging starts at the handle at once (no long press) and the list scrolls when
/// the finger is near its edge. The first pending stop is blue. The back arrow changes nothing;
/// "Save order" saves (see DeliveryRepository.saveStopOrder), shows a short blue confirmation and
/// returns true.
class _OrderPage extends ConsumerStatefulWidget {
  final Delivery delivery;
  final int Function(DeliveryStop) numberOf;
  const _OrderPage({required this.delivery, required this.numberOf});

  @override
  ConsumerState<_OrderPage> createState() => _OrderPageState();
}

class _OrderPageState extends ConsumerState<_OrderPage> {
  late final List<DeliveryStop> _finished;
  late List<DeliveryStop> _pending;

  /// The places (1, 2, 3 ...) the pending stops take in the full list. The stops move between these
  /// places; the numbers on the screen change while dragging.
  late final List<int> _places;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _finished = [];
    _pending = [];
    _places = [];
    final all = widget.delivery.stops;
    for (var i = 0; i < all.length; i++) {
      final s = all[i];
      if (s.status == DeliveryStopStatus.pending) {
        _pending.add(s);
        _places.add(i + 1);
      } else {
        _finished.add(s);
      }
    }
  }

  Future<void> _save() async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      final repo = ref.read(deliveryRepositoryProvider);
      final changed = await repo.saveStopOrder(widget.delivery.id, [
        for (final s in _pending) s.id,
      ]);
      if (changed) {
        try {
          await ref.read(auditLoggerProvider).stopOrderChanged(
                deliveryId: widget.delivery.id,
                stops: _pending.length,
              );
        } catch (_) {}
        if (!mounted) return;
        await Navigator.of(context).push(
          savedRoute<void>(
            context,
            const FlashScreen(
              bg: DC.blue,
              icon: Icons.swap_vert,
              wordKey: 'ordersaved',
            ),
          ),
        );
      }
      if (mounted) Navigator.of(context).pop(changed);
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(e.toString().replaceFirst('Bad state: ', ''))),
      );
    }
  }

  Widget _numberCircle(int n, bool first) => Container(
        width: 44,
        height: 44,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: first ? DC.blue : DC.card,
          shape: BoxShape.circle,
          border: first ? null : Border.all(color: DC.mute, width: 2),
        ),
        child: Text(
          '$n',
          style: TextStyle(
            fontSize: 19,
            fontWeight: FontWeight.w900,
            color: first ? Colors.white : DC.ink,
          ),
        ),
      );

  Widget _pendingRow(int i) {
    final s = _pending[i];
    final first = i == 0;
    return Padding(
      key: ValueKey(s.id),
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: DC.card,
        borderRadius: BorderRadius.circular(14),
        elevation: first ? 2 : 0,
        child: Container(
          constraints: const BoxConstraints(minHeight: 68),
          padding: const EdgeInsetsDirectional.only(start: 12),
          decoration: first
              ? BoxDecoration(
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: DC.blue, width: 2.5),
                )
              : null,
          child: Row(
            children: [
              _numberCircle(_places[i], first),
              const SizedBox(width: 12),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Text(
                    s.customerName,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w800,
                      color: DC.ink,
                    ),
                  ),
                ),
              ),
              s.isPickup
                  ? const GoodsIcon(
                      badge: GoodsBadge.pickup,
                      size: 24,
                      color: DC.purple,
                    )
                  : TruckIcon( size: 24, color: DC.blue),
              // a large handle: dragging starts here at once, without a long press
              ReorderableDragStartListener(
                index: i,
                child: SizedBox(
                  width: 64,
                  height: 56,
                  child: Icon(Icons.drag_handle, size: 38, color: DC.ink),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _lockedRow(DeliveryStop s) {
    final ok = s.status == DeliveryStopStatus.delivered;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Container(
        constraints: const BoxConstraints(minHeight: 60),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: DC.card,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: ok ? DC.green : DC.red, width: 2),
        ),
        child: Row(
          children: [
            StopDot(stop: s, number: widget.numberOf(s)),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                s.customerName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w700,
                  color: DC.mute,
                ),
              ),
            ),
            Icon(Icons.lock, size: 22, color: DC.mute),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    DC.sync(context);
    return DriverScope(
      child: DriverDir(child: Scaffold(
          backgroundColor: DC.bg,
          appBar: AppBar(
            backgroundColor: DC.card,
            foregroundColor: DC.ink,
            surfaceTintColor: DC.card,
            toolbarHeight: 58,
            leading: const BackButton(), // changes nothing
            title: Bi.w('changeorder', color: DC.ink, urSize: 21, enSize: 12),
          ),
          body: ReorderableListView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
            buildDefaultDragHandles: false,
            header: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.only(bottom: 10, top: 4),
                  child: Row(
                    children: [
                      Icon(Icons.drag_handle, size: 26, color: DC.mute),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Bi.w(
                          'holddrag',
                          color: DC.mute,
                          urSize: 15,
                          enSize: 11,
                        ),
                      ),
                    ],
                  ),
                ),
                for (final s in _finished) _lockedRow(s),
              ],
            ),
            onReorder: (oldIndex, newIndex) {
              setState(() {
                if (newIndex > oldIndex) newIndex -= 1;
                final item = _pending.removeAt(oldIndex);
                _pending.insert(newIndex, item);
              });
            },
            children: [
              for (var i = 0; i < _pending.length; i++) _pendingRow(i)
            ],
          ),
          bottomNavigationBar: Material(
            color: DC.card,
            elevation: 10,
            child: SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
                child: SizedBox(
                  height: 56,
                  child: ElevatedButton(
                    onPressed: _saving ? null : _save,
                    style: ElevatedButton.styleFrom(
                      backgroundColor: DC.blue,
                      foregroundColor: Colors.white,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(16),
                      ),
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        const Icon(Icons.swap_vert,
                            size: 30, color: Colors.white),
                        const SizedBox(width: 12),
                        Flexible(
                          child: Bi.w(
                            'saveorder',
                            color: Colors.white,
                            urSize: 21,
                            enSize: 13,
                            align: TextAlign.center,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
