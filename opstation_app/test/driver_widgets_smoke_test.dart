import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:Opstation/features/dispatch/models/delivery.dart';
import 'package:Opstation/features/driver/presentation/driver_location_prompt.dart';
import 'package:Opstation/features/driver/presentation/driver_stop_screens.dart';
import 'package:Opstation/features/driver/ui/driver_colors.dart';
import 'package:Opstation/features/driver/ui/driver_job_widgets.dart';

DeliveryStop stop(int i, DeliveryStopStatus st, {String type = 'delivery'}) => DeliveryStop(
      id: 's$i', deliveryId: 'd', customerId: 'c$i', customerCode: 'C$i',
      customerName: 'Al-Madina Autos $i', sequence: i, itemDescription: 'x',
      amount: i.isEven ? 0 : 12500, paymentType: PaymentType.values.first, status: st, stopType: type);

Delivery job(int n) => Delivery(
      id: 'd', driverId: 'u', driverName: 'Ali', driverRole: 'driver', createdBy: 'a',
      createdByName: 'A', createdByRole: 'admin', createdAt: DateTime(2026, 12, 24, 9),
      startedAt: DateTime(2026, 12, 24, 10), completedAt: null, status: DeliveryStatus.inProgress, notes: null,
      stops: [for (var i = 0; i < n; i++) stop(i + 1, i < n ~/ 3 ? DeliveryStopStatus.delivered : (i == n ~/ 3 ? DeliveryStopStatus.failed : DeliveryStopStatus.pending), type: i % 4 == 3 ? 'pickup' : 'delivery')]);

void main() {
  for (final dark in [false, true]) {
    for (final n in [1, 2, 5, 20]) {
      testWidgets('road+counters n=$n dark=$dark @360', (t) async {
        t.view.physicalSize = const Size(360, 800);
        t.view.devicePixelRatio = 1;
        final d = job(n);
        await t.pumpWidget(ProviderScope(child: MaterialApp(
          theme: dark ? ThemeData.dark() : ThemeData.light(),
          home: Builder(builder: (c) => DriverScope(child: Scaffold(
            backgroundColor: DC.bg,
            body: ListView(padding: const EdgeInsets.all(16), children: [
              JobRoad(stops: d.stops, currentId: d.stops.firstWhere((s) => s.status == DeliveryStopStatus.pending, orElse: () => d.stops.first).id, onTap: (_) {}),
              const SizedBox(height: 10),
              JobCounters(d: d),
            ])))))));
        await t.pump();
        expect(tester(t), isNull);
      });
    }
  }
  testWidgets('flash + location prompt @360', (t) async {
    t.view.physicalSize = const Size(360, 640);
    t.view.devicePixelRatio = 1;
    await t.pumpWidget(const ProviderScope(child: MaterialApp(home: FlashScreen(bg: Color(0xFF1D4ED8), icon: Icons.local_shipping, wordKey: 'newjobin', ms: 1500))));
    await t.pump(const Duration(milliseconds: 1600));
    await t.pumpWidget(const ProviderScope(child: MaterialApp(home: DriverLocationPrompt())));
    await t.pump();
  });
}

Object? tester(WidgetTester t) => t.takeException();
