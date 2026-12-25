import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../ui/driver_colors.dart';
import '../ui/driver_i18n.dart';

/// Three large choices, each with a sample green button. Saved on the phone for this driver.
class DriverLanguagePage extends ConsumerWidget {
  const DriverLanguagePage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    DC.sync(context);
    ref.watch(driverFontProvider);
    final current = ref.watch(driverLangProvider);

    Widget sample(DriverLang lang) {
      final ur = Text(
        urWord('delivered'),
        textDirection: TextDirection.rtl,
        maxLines: 1,
        style: TextStyle(
          fontFamily: 'NotoNastaliqUrdu',
          fontSize: lang == DriverLang.both ? 22 : 24,
          height: 1.9,
          color: Colors.white,
          fontWeight: FontWeight.w800,
          fontVariations: const [FontVariation('wght', 700)],
        ),
      );
      final en = Text(
        enWord('delivered'),
        maxLines: 1,
        style: TextStyle(
            fontSize: lang == DriverLang.both ? 13 : 20,
            height: 1.2,
            color: Colors.white,
            fontWeight: FontWeight.w800),
      );
      return Container(
        height: 56,
        alignment: Alignment.center,
        decoration: BoxDecoration(
            color: DC.green, borderRadius: BorderRadius.circular(16)),
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: switch (lang) {
            DriverLang.urdu => ur,
            DriverLang.english => en,
            DriverLang.both =>
              Column(mainAxisSize: MainAxisSize.min, children: [ur, en]),
          },
        ),
      );
    }

    Widget option(DriverLang lang, String title) {
      final on = current == lang;
      return Padding(
        padding: const EdgeInsets.only(bottom: 14),
        child: Material(
          color: DC.card,
          borderRadius: BorderRadius.circular(18),
          child: InkWell(
            borderRadius: BorderRadius.circular(18),
            onTap: () => ref.read(driverLangProvider.notifier).set(lang),
            child: Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(18),
                border: Border.all(
                    color: on ? DC.blue : DC.grey, width: on ? 3 : 2),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(children: [
                    Icon(
                        on
                            ? Icons.radio_button_checked
                            : Icons.radio_button_unchecked,
                        size: 30,
                        color: on ? DC.blue : DC.mute),
                    const SizedBox(width: 12),
                    Expanded(
                        child: Text(title,
                            style: TextStyle(
                                fontSize: 19,
                                fontWeight: FontWeight.w800,
                                color: DC.ink))),
                    if (on)
                      const Icon(Icons.check_circle, size: 28, color: DC.blue),
                  ]),
                  const SizedBox(height: 12),
                  sample(lang),
                ],
              ),
            ),
          ),
        ),
      );
    }

    return DriverDir(child: Scaffold(
        backgroundColor: DC.bg,
        appBar: AppBar(
          backgroundColor: DC.blue,
          foregroundColor: Colors.white,
          toolbarHeight: 58,
          leading: IconButton(
              icon: const Icon(Icons.arrow_back, size: 28),
              onPressed: () => Navigator.of(context).pop()),
          title: Row(children: [
            const Icon(Icons.translate, size: 26, color: Colors.white),
            const SizedBox(width: 10),
            Expanded(
                child: Bi.w('language',
                    color: Colors.white, urSize: 20, enSize: 12)),
          ]),
        ),
        body: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            option(DriverLang.both, 'اردو + English'),
            option(DriverLang.urdu, 'اردو'),
            option(DriverLang.english, 'English'),
          ],
        ),
      ),
    );
  }
}
