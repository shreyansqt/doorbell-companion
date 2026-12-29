import 'package:doorbell_companion/main.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('Camera rotation defaults to 90 degrees and saves the chosen value', (tester) async {
    const channel = MethodChannel('doorbell_companion');
    final messenger = tester.binding.defaultBinaryMessenger;
    final status = <String, Object>{'haConnected': true};
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'setCameraRotation') {
        status['cameraRotation'] = call.arguments['degrees'] as int;
      }
      return status;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    final controller = DoorbellCompanionController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(MaterialApp(home: SettingsScreen(controller: controller)));
    await tester.pumpAndSettle();
    final dropdown = find.byType(DropdownButton<int>);
    expect(tester.widget<DropdownButton<int>>(dropdown).value, 90);
    for (final degrees in [0, 270]) {
      await tester.tap(dropdown);
      await tester.pumpAndSettle();
      await tester.tap(find.text('$degrees°').last);
      await tester.pumpAndSettle();
      expect(status['cameraRotation'], degrees);
      expect(tester.widget<DropdownButton<int>>(dropdown).value, degrees);
    }
  });
}
