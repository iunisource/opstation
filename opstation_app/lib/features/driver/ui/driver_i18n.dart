import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/database/app_database_provider.dart';
import '../../auth/providers/auth_controller.dart';

/// Language of the driver Job screens: Urdu + English (default), Urdu only, or English.
/// Saved on the phone for the signed-in driver (key driver.lang.<userId>), so it works offline.
enum DriverLang { both, urdu, english }

const _urduFont = 'NotoNastaliqUrdu';
const kUrduFont = _urduFont;

/// Loads the bundled Noto Nastaliq Urdu font once (an asset, so it also works offline).
final driverFontProvider = FutureProvider<bool>((ref) async {
  try {
    final loader = FontLoader(_urduFont)
      ..addFont(rootBundle.load('assets/fonts/NotoNastaliqUrdu.ttf'));
    await loader.load();
    return true;
  } catch (_) {
    return false;
  }
});

class DriverLangController extends Notifier<DriverLang> {
  String? _userId;

  @override
  DriverLang build() {
    _userId = ref.watch(authControllerProvider).valueOrNull?.id;
    _load();
    return DriverLang.both;
  }

  String get _key => 'driver.lang.$_userId';

  Future<void> _load() async {
    final id = _userId;
    if (id == null) return;
    try {
      final v = await ref.read(appDatabaseProvider).getConfig(_key);
      final lang = switch (v) {
        'urdu' => DriverLang.urdu,
        'english' => DriverLang.english,
        'both' => DriverLang.both,
        _ => null,
      };
      if (lang != null && lang != state) state = lang;
    } catch (_) {}
  }

  Future<void> set(DriverLang lang) async {
    state = lang;
    final id = _userId;
    if (id == null) return;
    try {
      await ref.read(appDatabaseProvider).setConfig(_key, lang.name);
    } catch (_) {}
  }
}

final driverLangProvider = NotifierProvider<DriverLangController, DriverLang>(
    DriverLangController.new);

/// Everyday words, [Urdu, English]. Failure reasons are SAVED in English with the same text as
/// before; this only changes what is shown.
const Map<String, List<String>> kDriverWords = {
  'job': ['ٹرپ', 'Job'],
  'delivery': ['ڈیلیوری دینی ہے', 'Delivery'],
  'pickup': ['مال اٹھانا ہے', 'Pickup'],
  'maps': ['لوکیشن دیکھیں', 'Open in Maps'],
  'noaddr': ['لوکیشن نہیں ہے', 'No address saved'],
  'takecash': ['کیش لینا ہے', 'Take cash'],
  'credit': ['ادھار، کیش نہیں لینا', 'Credit, take no cash'],
  'nopay': ['کیش نہیں لینا', 'No payment'],
  'delivered': ['ڈیلیور ہو گیا', 'Delivered'],
  'pickedup': ['مال اٹھا لیا', 'Picked up'],
  'notdone': ['نہیں ہوا', 'Not done'],
  'next': ['اگلا اسٹاپ', 'Next stop'],
  'others': ['باقی اسٹاپ', 'Other stops'],
  'finished': ['پچھلے اسٹاپ', 'Finished stops'],
  'slidestart': ['ٹرپ شروع کریں', 'Slide to start job'],
  'scanstart': ['گاڑی کا کیو آر اسکین کریں', 'Scan vehicle QR to start job'],
  'slideend': ['ٹرپ ختم کریں', 'Slide to end job'],
  'endnow': ['ٹرپ ابھی ختم کریں', 'Slide to end now'],
  'cashgot': ['کتنا کیش ملا؟', 'Cash received'],
  'full': ['پورا کیش', 'Full amount'],
  'change': ['رقم تبدیل کریں', 'Change amount'],
  'short': ['کم ملا', 'Short'],
  'takephoto': ['فوٹو لیں', 'Take photo'],
  'onemore': ['ایک اور فوٹو', 'One more'],
  'photofirst': ['پہلے فوٹو لیں', 'Photo first'],
  'amountfirst': ['پہلے رقم لکھیں', 'Amount first'],
  'reasonfirst': ['پہلے وجہ بتائیں', 'Reason first'],
  'confirmdel': ['ڈیلیوری کنفرم کریں', 'Confirm delivered'],
  'confirmpick': ['پک اپ کنفرم کریں', 'Confirm picked up'],
  'confirmnot': ['کنفرم کریں', 'Confirm not done'],
  'why': ['کیا وجہ ہے؟', 'Why not?'],
  'r_na': ['دکاندار نہیں ملا', 'Customer not available'],
  'r_refused': ['مال لینے سے منع کیا', 'Refused delivery'],
  'r_closed': ['دکان بند ہے', 'Shop closed'],
  'r_pay': ['پیمنٹ تیار نہیں', 'Payment not ready'],
  'r_addr': ['ایڈریس غلط ہے', 'Wrong address'],
  'r_veh': ['گاڑی خراب ہو گئی', 'Vehicle issue'],
  'r_other': ['کوئی اور وجہ', 'Other'],
  'describe': ['کیا مسئلہ ہوا؟', 'Describe what happened'],
  'endedearly': ['ٹرپ پہلے ختم کر دیا', 'Job ended early by driver'],
  'jobdone': ['ٹرپ مکمل ہو گیا', 'Job completed'],
  'totalcash': ['کل کیش', 'Cash collected (whole job)'],
  'cashone': ['کیش ملا', 'Cash collected (one stop)'],
  'far': ['دکان سے دور', 'Far from shop'],
  'nogps': ['لوکیشن نہیں ملی', 'No GPS'],
  'visited': ['وزٹ ہو گیا', 'Visited'],
  'cancelled': ['کینسل ہو گیا', 'Cancelled'],
  'language': ['زبان', 'Language'],
  // ---- job screen: call, listen, search, order
  'call': ['کال کریں', 'Call'],
  'nonum': ['نمبر نہیں', 'No number'],
  'listen': ['سنیں', 'Listen'],
  'nourdu': ['اردو آواز فون میں نہیں ہے', 'Urdu voice is not installed'],
  'search': ['ڈھونڈیں', 'Search'],
  'searchhint': ['دکان کا نام یا نمبر', 'Shop name or number'],
  'notfound': ['نہیں ملا', 'Nothing found'],
  'order': ['ترتیب', 'Order'],
  'changeorder': ['ترتیب بدلیں', 'Change order'],
  'holddrag': ['پکڑ کر اوپر نیچے کریں', 'Hold and drag up or down'],
  'saveorder': ['ترتیب محفوظ کریں', 'Save order'],
  'ordersaved': ['ترتیب بدل گئی', 'Order changed'],
  // ---- home screen
  'hi': ['السلام علیکم', 'Hi'],
  'newjob': ['نیا ٹرپ', 'New job'],
  'openjob': ['ٹرپ کھولیں', 'Open job'],
  'jobrunning': ['ٹرپ جاری ہے', 'Job running'],
  'continue': ['آگے چلیں', 'Continue'],
  'nojob': ['ابھی کوئی ٹرپ نہیں', 'No job right now'],
  'nojobsub': ['نیا ٹرپ یہاں نظر آئے گا', 'New jobs will show here'],
  'nextjob': ['اگلا ٹرپ', 'Next job'],
  'finishfirst': ['پہلے یہ ٹرپ مکمل کریں', 'Finish the running job first'],
  'newjobin': ['نیا ٹرپ آ گیا', 'New job assigned'],
  'last7': ['پچھلے 7 دن', 'Last 7 days'],
  'freeroute': ['فری روٹ', 'Free route'],
  'history': ['پچھلے ٹرپ', 'History'],
  'reports': ['رپورٹس', 'Reports'],
  'settings': ['سیٹنگز', 'Settings'],
  'sound': ['آواز', 'Sound'],
  'darkmode': ['ڈارک موڈ', 'Dark mode'],
  'signout': ['لاگ آؤٹ', 'Sign out'],
  'setpass': ['اپنا پاس ورڈ بنائیں', 'Set your own password'],
  'signin': ['دوبارہ سائن اِن کریں', 'Sign in again'],
  'updateapp': ['ایپ اپڈیٹ کریں', 'Update the app'],
  'locon': ['لوکیشن آن کریں', 'Turn on location'],
  'locwhy': [
    'لوکیشن صرف اسٹاپ مارک کرتے وقت لی جاتی ہے',
    'Taken only when you mark a stop'
  ],
  'allow': ['اجازت دیں', 'Allow'],
  'notnow': ['ابھی نہیں', 'Maybe later'],
  'deliveriesn': ['ڈیلیوری', 'Deliveries'],
  'pickupsn': ['پک اپ', 'Pickups'],
  'cashtotal': ['کل کیش', 'Cash to take'],
  'assignedat': ['ملا', 'Assigned'],
  'visitsn': ['وزٹ', 'Visits'],
  'startedat': ['شروع', 'Started'],
  // ---- trip distance, vehicle issue, SOS
  'totaldist': ['کل فاصلہ', 'Total distance'],
  'distnote': [
    'فاصلہ ریکارڈ شدہ لوکیشنز کو جوڑ کر نکالا گیا',
    'Added up from the recorded locations'
  ],
  'ok': ['ٹھیک ہے', 'OK'],
  'issue': ['گاڑی کا مسئلہ', 'Vehicle issue'],
  'reportissue': ['گاڑی کا مسئلہ بتائیں', 'Report a vehicle issue'],
  'whatwrong': ['کیا خراب ہے؟', 'What is wrong?'],
  'c_brakes': ['بریک', 'Brakes'],
  'c_tyre': ['ٹائر', 'Tyre'],
  'c_engine': ['انجن', 'Engine'],
  'c_fluids': ['تیل / پانی', 'Oil / water'],
  'c_battery': ['بیٹری', 'Battery'],
  'c_lights': ['لائٹیں', 'Lights'],
  'c_accident': ['حادثہ', 'Accident'],
  'c_body': ['اے سی / ڈھانچہ', 'AC / body'],
  'c_other': ['کچھ اور', 'Other'],
  'howserious': ['کتنا سنگین؟', 'How serious?'],
  's_ok': ['چل سکتی ہے', 'Can drive'],
  's_soon': ['جلد مرمت چاہیے', 'Repair soon'],
  's_stop': ['نہیں چل سکتی', 'Cannot drive'],
  'photo': ['تصویر', 'Photo'],
  'note': ['نوٹ لکھیں', 'Write a note'],
  'sendoffice': ['دفتر کو بھیجیں', 'Send to office'],
  'issuesent': ['مسئلہ دفتر کو بھیج دیا', 'Issue sent to the office'],
  'novehicle': ['گاڑی چنیں', 'Choose the vehicle'],
  'sos': ['ایس او ایس', 'SOS'],
  'sosholdt': [
    'مدد کا پیغام بھیجنے کے لیے 3 سیکنڈ دبائے رکھیں',
    'Hold for 3 seconds to send the distress message'
  ],
  'sosgoes': [
    'پیغام ایس ایم ایس، واٹس ایپ اور ای میل پر جائے گا، ساتھ آپ کی لوکیشن اور گاڑی نمبر',
    'Goes out by SMS, WhatsApp and email, with your location and vehicle number'
  ],
  'cancel': ['منسوخ', 'Cancel'],
  'sossent': ['مدد کا پیغام بھیج دیا گیا', 'SOS sent'],
  'sosqueued': [
    'سگنل نہیں ہے۔ سگنل آتے ہی پیغام چلا جائے گا',
    'No signal: the message goes as soon as there is signal'
  ],
  'whotold': ['کس کس کو گیا', 'Who was told'],
  'locshared': ['آپ کی لوکیشن ساتھ گئی', 'Location shared'],
  'locnone': ['لوکیشن نہیں ملی', 'Location not available'],
  'call1122': ['1122 پر کال کریں', 'Call 1122'],
  'imsafe': ['میں محفوظ ہوں', 'I am safe'],
  'opensms': ['ایس ایم ایس کھولیں', 'Open SMS'],
  'openwa': ['واٹس ایپ کھولیں', 'Open WhatsApp'],
  'sent': ['گیا', 'Sent'],
  'waiting': ['انتظار', 'Waiting'],
  'failed': ['نہیں گیا', 'Failed'],
  'notset': ['سیٹ نہیں', 'Not set up'],
  'nocontacts': [
    'ابھی کوئی رابطہ نمبر نہیں لگا، دفتر سے کہیں',
    'No SOS contacts yet: tell the office'
  ],
  'safesent': ['خیریت کا پیغام بھیج دیا', 'All-clear sent'],
};

/// The English text a failure reason is saved as -> its word key.
const Map<String, String> kReasonKeys = {
  'Customer not available': 'r_na',
  'Refused delivery': 'r_refused',
  'Shop closed': 'r_closed',
  'Payment not ready': 'r_pay',
  'Wrong address': 'r_addr',
  'Vehicle issue': 'r_veh',
  'Other': 'r_other',
  'Job ended early by driver': 'endedearly',
};

String urWord(String k) => kDriverWords[k]?[0] ?? k;
String enWord(String k) => kDriverWords[k]?[1] ?? k;

/// "12,500".
String commas(num n) {
  final neg = n < 0;
  final s = n.abs().round().toString();
  final b = StringBuffer();
  for (var i = 0; i < s.length; i++) {
    if (i > 0 && (s.length - i) % 3 == 0) b.write(',');
    b.write(s[i]);
  }
  return '${neg ? '-' : ''}$b';
}

/// "Rs 12,500".
String rs(num n) => 'Rs ${commas(n)}';

/// A label in the driver's language: Urdu large and English small (or one of them alone).
/// The layout stays left to right in all three; only the Urdu text itself runs right to left.
/// One line, shrunk to fit.
class Bi extends ConsumerWidget {
  final String ur;
  final String en;
  final Color color;
  final double urSize;
  final double enSize;
  final bool bold;
  final TextAlign align;
  final bool shrink;
  final int maxLines;

  const Bi({
    super.key,
    required this.ur,
    required this.en,
    this.color = const Color(0xFF0F172A),
    this.urSize = 20,
    this.enSize = 12,
    this.bold = true,
    this.align = TextAlign.left,
    this.shrink = true,
    this.maxLines = 1,
  });

  /// From the word list.
  Bi.w(
    String key, {
    Key? key2,
    this.color = const Color(0xFF0F172A),
    this.urSize = 20,
    this.enSize = 12,
    this.bold = true,
    this.align = TextAlign.left,
    this.shrink = true,
    this.maxLines = 1,
  })  : ur = urWord(key),
        en = enWord(key),
        super(key: key2);

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watch(driverFontProvider); // rebuilds once the font is ready
    final lang = ref.watch(driverLangProvider);
    final weight = bold ? FontWeight.w800 : FontWeight.w500;
    Text urText(double size) => Text(
          ur,
          textDirection: TextDirection.rtl,
          textAlign: align,
          maxLines: maxLines,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontFamily: _urduFont,
            fontSize: size,
            height: 1.9,
            color: color,
            fontWeight: weight,
            fontVariations: [FontVariation('wght', bold ? 700 : 500)],
          ),
        );
    Text enText(double size) => Text(
          en,
          textDirection: TextDirection.ltr,
          textAlign: align,
          maxLines: maxLines,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
              fontSize: size, height: 1.2, color: color, fontWeight: weight),
        );
    final cross = switch (align) {
      TextAlign.center => CrossAxisAlignment.center,
      TextAlign.right || TextAlign.end => CrossAxisAlignment.end,
      _ => CrossAxisAlignment.start,
    };
    final Widget body = switch (lang) {
      DriverLang.urdu => urText(urSize),
      DriverLang.english => enText(enSize * 1.45 < 14 ? 14 : enSize * 1.45),
      DriverLang.both => Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: cross,
          children: [urText(urSize), enText(enSize)],
        ),
    };
    if (!shrink) return body;
    final fitAlign = switch (align) {
      TextAlign.center => Alignment.center,
      TextAlign.right || TextAlign.end => Alignment.centerRight,
      _ => Alignment.centerLeft,
    };
    return FittedBox(fit: BoxFit.scaleDown, alignment: fitAlign, child: body);
  }
}
