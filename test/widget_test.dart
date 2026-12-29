import 'package:flutter_test/flutter_test.dart';
import 'package:agrimetrics/main.dart';

void main() {
  testWidgets('AgriMetrics opens its mobile welcome screen', (tester) async {
    await tester.pumpWidget(const AgriMetricsApp());
    await tester.pumpAndSettle();

    expect(find.text('AgriMetrics'), findsOneWidget);
    expect(find.text('Se connecter'), findsOneWidget);
  });
}
