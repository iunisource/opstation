import 'package:flutter/material.dart';

import '../../dispatch/models/delivery.dart';
import 'driver_colors.dart';
import 'driver_i18n.dart';
import 'driver_widgets.dart';

// Shared by the Job screen and the driver home: the little circle of a stop, the road of stops and
// the three counters.

/// The little circle of a stop: number while waiting, truck when current, check when done,
/// red square with a cross when not done. The meaning never rests on colour alone.
class StopDot extends StatelessWidget {
  final DeliveryStop stop;
  final int number;
  final bool current;
  final double size;
  const StopDot({
    super.key,
    required this.stop,
    required this.number,
    this.current = false,
    this.size = 40,
  });

  @override
  Widget build(BuildContext context) {
    switch (stop.status) {
      case DeliveryStopStatus.delivered:
        return Container(
          width: size,
          height: size,
          decoration: const BoxDecoration(
            color: DC.green,
            shape: BoxShape.circle,
          ),
          child: Icon(Icons.check, color: Colors.white, size: size * 0.62),
        );
      case DeliveryStopStatus.failed:
        return Container(
          width: size,
          height: size,
          decoration: BoxDecoration(
            color: DC.red,
            borderRadius: BorderRadius.circular(size * 0.2),
          ),
          child: Icon(Icons.close, color: Colors.white, size: size * 0.62),
        );
      case DeliveryStopStatus.pending:
        if (current) {
          return Container(
            width: size,
            height: size,
            decoration: BoxDecoration(
              color: stop.isPickup ? DC.purple : DC.blue,
              shape: BoxShape.circle,
              boxShadow: const [
                BoxShadow(
                  color: Color(0x551D4ED8),
                  blurRadius: 8,
                  offset: Offset(0, 2),
                ),
              ],
            ),
            child: Icon(
              Icons.local_shipping,
              color: Colors.white,
              size: size * 0.55,
            ),
          );
        }
        return Container(
          width: size,
          height: size,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: DC.card,
            shape: BoxShape.circle,
            border: Border.all(color: DC.mute, width: 2),
          ),
          child: Text(
            '$number',
            style: TextStyle(
              fontSize: size * 0.42,
              fontWeight: FontWeight.w800,
              color: DC.ink,
            ),
          ),
        );
    }
  }
}

/// A line with one circle per stop and a flag at the end. Tappable, scrolls sideways.
class JobRoad extends StatefulWidget {
  final List<DeliveryStop> stops;
  final String? currentId;
  final ValueChanged<DeliveryStop> onTap;
  const JobRoad({
    super.key,
    required this.stops,
    required this.currentId,
    required this.onTap,
  });

  @override
  State<JobRoad> createState() => _JobRoadState();
}

class _JobRoadState extends State<JobRoad> {
  final _scroll = ScrollController();
  static const _slot = 76.0; // width of one stop + its line

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _toCurrent());
  }

  @override
  void didUpdateWidget(covariant JobRoad old) {
    super.didUpdateWidget(old);
    if (old.currentId != widget.currentId)
      WidgetsBinding.instance.addPostFrameCallback((_) => _toCurrent());
  }

  void _toCurrent() {
    if (!_scroll.hasClients) return;
    final i = widget.stops.indexWhere((s) => s.id == widget.currentId);
    if (i < 0) return;
    final target =
        (i * _slot - _scroll.position.viewportDimension / 2 + _slot / 2).clamp(
          0.0,
          _scroll.position.maxScrollExtent,
        );
    final reduce = MediaQuery.of(context).disableAnimations;
    if (reduce) {
      _scroll.jumpTo(target);
    } else {
      _scroll.animateTo(
        target,
        duration: const Duration(milliseconds: 250),
        curve: Curves.easeOut,
      );
    }
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final stops = widget.stops;
    return Container(
      height: 96,
      decoration: BoxDecoration(
        color: DC.card,
        borderRadius: BorderRadius.circular(16),
      ),
      child: SingleChildScrollView(
        controller: _scroll,
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            for (var i = 0; i < stops.length; i++) ...[
              _item(stops[i], i),
              // the line to the next stop (or to the flag)
              Container(
                width: 26,
                height: 5,
                decoration: BoxDecoration(
                  color: stops[i].status == DeliveryStopStatus.delivered
                      ? DC.green
                      : DC.grey,
                  borderRadius: BorderRadius.circular(3),
                ),
              ),
            ],
            SizedBox(
              width: 48,
              height: 48,
              child: Icon(Icons.sports_score, size: 34, color: DC.ink),
            ),
          ],
        ),
      ),
    );
  }

  Widget _item(DeliveryStop s, int i) {
    final isCurrent = s.id == widget.currentId;
    return InkWell(
      onTap: () => widget.onTap(s),
      borderRadius: BorderRadius.circular(30),
      child: SizedBox(
        width: 48,
        height: 84,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            StopDot(
              stop: s,
              number: i + 1,
              current: isCurrent,
              size: isCurrent ? 50 : 40,
            ),
            const SizedBox(height: 2),
            // The number is always readable (under the truck, check or cross).
            Text(
              isCurrent || s.status != DeliveryStopStatus.pending
                  ? '${i + 1}'
                  : '',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w800,
                color: DC.ink,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _CounterBox extends StatelessWidget {
  final Color bg;
  final Color fg;
  final Widget icon;
  final String value;
  final Widget label;
  const _CounterBox({
    required this.bg,
    required this.fg,
    required this.icon,
    required this.value,
    required this.label,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      constraints: const BoxConstraints(minHeight: 96),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              icon,
              const SizedBox(width: 6),
              Flexible(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    value,
                    style: TextStyle(
                      fontSize: 24,
                      fontWeight: FontWeight.w900,
                      color: fg,
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 2),
          label,
        ],
      ),
    );
  }
}

/// Green "1/5", red "0", yellow "Rs 0" collected. A job with only pickups shows the pickup count
/// (purple) in place of cash, as before.
class JobCounters extends StatelessWidget {
  final Delivery d;
  const JobCounters({super.key, required this.d});

  @override
  Widget build(BuildContext context) {
    final pickupsOnly = !d.hasDeliveries;
    return Row(
      children: [
        Expanded(
          child: _CounterBox(
            bg: DC.green,
            fg: Colors.white,
            icon: GoodsIcon(
              badge: pickupsOnly ? GoodsBadge.pickup : GoodsBadge.delivered,
              size: 22,
              color: Colors.white,
              onDark: true,
            ),
            value: '${d.deliveredCount}/${d.stops.length}',
            label: Bi.w(
              pickupsOnly ? 'pickedup' : 'delivered',
              color: Colors.white,
              urSize: 13,
              enSize: 10,
              align: TextAlign.center,
            ),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: _CounterBox(
            bg: DC.red,
            fg: Colors.white,
            icon: const GoodsIcon(
              badge: GoodsBadge.notDone,
              size: 22,
              color: Colors.white,
              onDark: true,
            ),
            value: '${d.failedCount}',
            label: Bi.w(
              'notdone',
              color: Colors.white,
              urSize: 13,
              enSize: 10,
              align: TextAlign.center,
            ),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: pickupsOnly
              ? _CounterBox(
                  bg: DC.purple,
                  fg: Colors.white,
                  icon: const GoodsIcon(
                    badge: GoodsBadge.pickup,
                    size: 22,
                    color: Colors.white,
                    onDark: true,
                  ),
                  value: '${d.pickupCount}',
                  label: Bi.w(
                    'pickup',
                    color: Colors.white,
                    urSize: 13,
                    enSize: 10,
                    align: TextAlign.center,
                  ),
                )
              : _CounterBox(
                  bg: DC.yellow,
                  fg: DC.dk,
                  icon: const Icon(Icons.payments, size: 24, color: DC.dk),
                  value: rs(d.cashCollected),
                  label: Bi.w(
                    'cashone',
                    color: DC.dk,
                    urSize: 13,
                    enSize: 10,
                    align: TextAlign.center,
                  ),
                ),
        ),
      ],
    );
  }
}

