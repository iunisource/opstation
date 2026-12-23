import 'package:flutter/material.dart';

import '../ui/driver_colors.dart';
import '../ui/driver_i18n.dart';

/// First login as a driver: a full page asking for the phone's location. A large pin, one line of
/// text, a large "Allow" and "Maybe later". Returns true for Allow, false for Maybe later.
/// (Same behaviour and saved flag as the old dialog: see DriverHomeScreen._maybePromptForGps.)
class DriverLocationPrompt extends StatelessWidget {
  const DriverLocationPrompt({super.key});

  @override
  Widget build(BuildContext context) {
    DC.sync(context);
    return DriverScope(
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: PopScope(
          canPop: false,
          child: Scaffold(
            backgroundColor: DC.bg,
            body: SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(24, 24, 24, 20),
                child: Column(
                  children: [
                    Expanded(
                      child: SingleChildScrollView(
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            const SizedBox(height: 24),
                            Container(
                              width: 190,
                              height: 190,
                              decoration: const BoxDecoration(color: DC.blue, shape: BoxShape.circle),
                              child: const Icon(Icons.location_on, size: 120, color: Colors.white),
                            ),
                            const SizedBox(height: 28),
                            Bi.w('locon', color: DC.ink, urSize: 30, enSize: 16, align: TextAlign.center),
                            const SizedBox(height: 10),
                            Bi.w('locwhy', color: DC.mute, urSize: 18, enSize: 13, bold: false, align: TextAlign.center),
                          ],
                        ),
                      ),
                    ),
                    SizedBox(
                      width: double.infinity,
                      height: 72,
                      child: ElevatedButton(
                        onPressed: () => Navigator.of(context).pop(true),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: DC.blue,
                          foregroundColor: Colors.white,
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
                        ),
                        child: Bi.w('allow', color: Colors.white, urSize: 24, enSize: 14, align: TextAlign.center),
                      ),
                    ),
                    const SizedBox(height: 10),
                    SizedBox(
                      width: double.infinity,
                      height: 60,
                      child: TextButton(
                        onPressed: () => Navigator.of(context).pop(false),
                        child: Bi.w('notnow', color: DC.mute, urSize: 19, enSize: 12, align: TextAlign.center),
                      ),
                    ),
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
