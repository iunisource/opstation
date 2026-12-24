import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:Opstation/features/driver/presentation/driver_sos_pages.dart';
import 'package:Opstation/features/driver/services/trip_distance.dart';

void main() {
  test('haversine: Lahore to Multan is about 300 km, same point is 0', () {
    final km = TripDistance.haversineKm(31.5204, 74.3587, 30.1575, 71.5249);
    expect(km, inInclusiveRange(290, 320));
    expect(TripDistance.haversineKm(31.5, 74.3, 31.5, 74.3), 0);
  });

  testWidgets('SOS hold page and header button build at 360 px, light and dark', (t) async {
    for (final mode in [ThemeMode.light, ThemeMode.dark]) {
      t.view.physicalSize = const Size(360 * 3, 740 * 3);
      t.view.devicePixelRatio = 3;
      await t.pumpWidget(ProviderScope(
        child: MaterialApp(
          themeMode: mode,
          theme: ThemeData.light(),
          darkTheme: ThemeData.dark(),
          home: const Scaffold(body: Column(children: [DriverSosButton(), Expanded(child: DriverSosHoldPage())])),
        ),
      ));
      await t.pump();
      expect(find.text('SOS'), findsWidgets);
      expect(tester(t), isNull);
    }
  });
}

Object? tester(WidgetTester t) => t.takeException();
