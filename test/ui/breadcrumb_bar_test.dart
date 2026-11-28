// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:teapodstream/ui/theme/app_colors.dart';
import 'package:teapodstream/ui/widgets/breadcrumb_bar.dart';

import '../helpers/ui_harness.dart';

void main() {
  final t = TeapodTokens.dark(AppColors.accentCyan);

  testWidgets('labels are lower case, an acronym keeps its casing', (tester) async {
    await pumpScreen(
      tester,
      Scaffold(
        body: BreadcrumbBar(t: t, parent: 'Configs', current: 'Scan QR'),
      ),
    );
    expect(find.text('configs'), findsOneWidget);
    expect(find.text('scan QR'), findsOneWidget);
  });

  testWidgets('a long label stays on one line in a narrow bar', (tester) async {
    await pumpScreen(
      tester,
      Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 160,
            child: BreadcrumbBar(t: t, parent: 'Маршрутизация', current: 'Раздельное туннелирование'),
          ),
        ),
      ),
    );
    expect(tester.takeException(), isNull);
    expect(tester.getSize(find.byType(BreadcrumbBar)).height, kMinInteractiveDimension);
  });
}
