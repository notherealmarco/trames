import 'package:flutter_localizations/flutter_localizations.dart' show GlobalWidgetsLocalizations;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' hide CornerRounding, RoundedPolygon;
import 'package:roma_transit/l10n/app_localizations.dart';
import 'package:roma_transit/swipe_slot.dart';

Widget _app(Widget child) => MaterialApp(
      locale: const Locale('en'),
      localizationsDelegates: const [
        AppLocalizations.delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
      ],
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(body: child),
    );

Widget _slot(int index, Object key, String text, {int count = 5}) => _app(SwipeSlot(
      index: index,
      itemKey: key,
      count: count,
      labels: [for (var i = 0; i < count; i++) 'r$i'],
      onChanged: (_) {},
      child: Text(text),
    ));

void main() {
  testWidgets('the card stays put when only its position changes (a bus before it left the list)', (t) async {
    await t.pumpWidget(_slot(2, 'ride-a', 'A'));
    await t.pumpAndSettle();
    await t.pumpWidget(_slot(1, 'ride-a', 'A', count: 4));
    await t.pump(const Duration(milliseconds: 100));
    expect(find.text('A'), findsOneWidget, reason: 'no slide: the same card, not an old and a new one');
  });

  testWidgets('another ride slides in', (t) async {
    await t.pumpWidget(_slot(1, 'ride-a', 'A'));
    await t.pumpAndSettle();
    await t.pumpWidget(_slot(2, 'ride-b', 'B'));
    await t.pump(const Duration(milliseconds: 100));
    expect(find.text('A'), findsOneWidget, reason: 'the old card is sliding out');
    expect(find.text('B'), findsOneWidget);
    await t.pumpAndSettle();
    expect(find.text('A'), findsNothing);
  });
}
