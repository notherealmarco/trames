import 'package:flutter_localizations/flutter_localizations.dart' show GlobalWidgetsLocalizations;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_3_expressive/material_3_expressive.dart';
import 'package:material_ui/material_ui.dart' hide CornerRounding, RoundedPolygon;
import 'package:roma_transit/backend/models.dart';
import 'package:roma_transit/l10n/app_localizations.dart';
import 'package:roma_transit/split_line_pill.dart';

// A list row's split pill: "88 / 3 / 19 / +2" when the 88, the tram 3, the
// tram 19, the 90 and the 62 all do the stretch from the same stop.

LineTag _line(String label, String color, {String mode = 'BUS'}) =>
    (label: label, mode: mode, colors: (color: color, text: '#FFFFFF'));

final bus88 = _line('88', '#AA0000'), tram3 = _line('3', '#00AA00', mode: 'TRAM');
final tram19 = _line('19', '#0000AA', mode: 'TRAM'), bus90 = _line('90', '#AA0000'), bus62 = _line('62', '#BB0000');

String _show(SplitPart p) => '${p.icon ? '[${p.mode}] ' : ''}${p.label} ${p.colors.color}${p.light ? ' light' : ''}';

void main() {
  test('each line in its own colours; the +n in those of the first line it stands for, lighter', () {
    expect(splitParts([bus88, tram3, tram19, bus90, bus62]).map(_show), [
      '[BUS] 88 #AA0000',
      '[TRAM] 3 #00AA00',
      '[TRAM] 19 #0000AA',
      '+2 #AA0000 light',
    ]);
    expect(splitParts([bus88, bus90, bus62, tram3, tram19]).map(_show), [
      '[BUS] 88 #AA0000',
      '90 #AA0000',
      '62 #BB0000',
      '+2 #00AA00 light',
    ]);
  });

  test('up to four lines: all shown, none lighter', () {
    expect(splitParts([bus88, tram3, tram19, bus90]).map(_show), [
      '[BUS] 88 #AA0000',
      '[TRAM] 3 #00AA00',
      '[TRAM] 19 #0000AA',
      '90 #AA0000',
    ]);
  });

  test('the mode icon on the first line and on lines of another mode', () {
    expect(splitParts([tram3, tram19, bus88]).map(_show), ['[TRAM] 3 #00AA00', '19 #0000AA', '[BUS] 88 #AA0000']);
  });

  test('after a walk: one segment less for lines, no icon on the first line unless the modes differ', () {
    expect(splitParts([bus88, bus90, bus62], walk: true).map(_show), ['88 #AA0000', '90 #AA0000', '62 #BB0000']);
    expect(splitParts([bus88, bus90, tram3, tram19], walk: true).map(_show), [
      '88 #AA0000',
      '90 #AA0000',
      '+2 #00AA00 light',
    ]);
    expect(splitParts([bus88, tram3], walk: true).map(_show), ['88 #AA0000', '[TRAM] 3 #00AA00']);
  });

  testWidgets('drawn with every line read out', (t) async {
    await t.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: const [
          AppLocalizations.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        theme: ThemeData(useMaterial3: true),
        builder: (context, c) =>
            M3ETheme(data: M3EThemeData.fromMaterial(Theme.of(context)), initialTheme: Brightness.light, child: c!),
        home: Scaffold(
          body: Column(
            children: [
              SplitLinePill(lines: [bus88, tram3, tram19, bus90, bus62]),
              SplitLinePill(walk: '20', walkColor: Colors.grey, lines: [bus88, tram3]),
            ],
          ),
        ),
      ),
    );
    expect(t.takeException(), isNull);
    expect(find.bySemanticsLabel(RegExp('88.*3.*19.*90.*62')), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('20.*88.*3')), findsOneWidget);
  });
}
