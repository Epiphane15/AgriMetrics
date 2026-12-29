import 'package:flutter_test/flutter_test.dart';
import 'package:agrimetrics/main.dart';

void main() {
  testWidgets('AgriMetrics opens the branded introduction', (tester) async {
    await tester.pumpWidget(const AgriMetricsApp());
    await tester.pumpAndSettle();

    expect(find.text('AgriMetrics'), findsOneWidget);
    expect(
      find.text('Mesurer aujourd’hui, mieux nourrir demain'),
      findsOneWidget,
    );
    expect(find.text('Commencer'), findsOneWidget);

    await tester.tap(find.text('Commencer'));
    await tester.pumpAndSettle();
    expect(find.text('Se connecter'), findsOneWidget);
  });
}
