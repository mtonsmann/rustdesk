import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/generated_bridge.dart';
import 'package:flutter_hbb/mobile/widgets/forwarded_microphone.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:uuid/uuid.dart';

class _Binding extends Fake implements RustdeskImpl {
  final requests = <String>[];

  @override
  String translate(
          {required String name, required String locale, dynamic hint}) =>
      name;

  @override
  Future<void> sessionToggleOption(
      {required SessionID sessionId,
      required String value,
      dynamic hint}) async {
    requests.add(value);
  }
}

class _Session extends Fake implements FFI {
  @override
  final sessionId = const Uuid().v4obj();
  @override
  final dialogManager = OverlayDialogManager();
  @override
  final String id = 'test-peer';
  @override
  bool closed = false;
}

void main() {
  late _Binding binding;
  late _Session session;
  late FfiModel model;
  late StreamEventHandler event;

  setUp(() {
    binding = _Binding();
    platformFFI.setBindingForTesting(binding);
    session = _Session();
    model = FfiModel(WeakReference(session));
    model.setConnectionType(session.id, true, true, 'TCP');
    event = model.startEventListener(model.sessionId, session.id);
  });

  Future<void> open(WidgetTester tester, {bool toolbar = true}) =>
      tester.pumpWidget(MaterialApp(
        navigatorKey: globalKey,
        theme: MyTheme.lightTheme,
        home: Scaffold(
          body: Column(children: [
            if (toolbar) ForwardedMicrophoneButton(model: model),
            ForwardedMicrophoneButton(model: model, overlay: true),
          ]),
        ),
      ));

  testWidgets('sharing starts by tap and can be canceled before capture',
      (tester) async {
    await open(tester);
    expect(binding.requests, isEmpty);
    await tester.tap(find.byTooltip('Share microphone with Mac'));
    expect(binding.requests, ['start-forwarded-microphone']);
    await event({'name': 'forwarded_microphone', 'state': 'pending'});
    await tester.pump();
    await tester.tap(find.text('Cancel mic sharing'));
    expect(binding.requests.last, 'stop-forwarded-microphone');
    await event({'name': 'forwarded_microphone', 'state': 'off'});
    await tester.pump();
    expect(find.text('Cancel mic sharing'), findsNothing);
  });

  testWidgets('hiding the toolbar leaves a stop button until disconnect',
      (tester) async {
    await open(tester, toolbar: false);
    await event({'name': 'forwarded_microphone', 'state': 'active'});
    await tester.pump();
    await tester.tap(find.text('Stop sharing mic'));
    expect(binding.requests, ['stop-forwarded-microphone']);
    model.clear();
    await tester.pump();
    expect(find.text('Stop sharing mic'), findsNothing);
  });

  testWidgets('a failed start shows the host error and offers a retry',
      (tester) async {
    await open(tester);
    await event({'name': 'forwarded_microphone', 'state': 'pending'});
    await tester.pump();
    await event({
      'name': 'forwarded_microphone',
      'state': 'error',
      'error': 'Choose BlackHole 2ch as the macOS input.',
    });
    await tester.pump();
    expect(find.text('Choose BlackHole 2ch as the macOS input.'),
        findsOneWidget);
    expect(find.byTooltip('Share microphone with Mac'), findsOneWidget);
    await tester.pump(const Duration(seconds: 6));
  });

  testWidgets('direct IP confirmation applies only to the current connection',
      (tester) async {
    model.setConnectionType(session.id, false, true, 'TCP');
    model.pi.platformAdditions = {'forwarded_microphone': 1};
    await open(tester);
    final start = find.byTooltip('Share microphone with Mac');
    await tester.tap(start);
    await tester.pumpAndSettle();
    expect(find.textContaining(session.id), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(binding.requests, isEmpty);

    await tester.tap(start);
    await tester.pumpAndSettle();
    model.pi.platformAdditions = {'forwarded_microphone': 1};
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    expect(binding.requests, isEmpty);

    await tester.tap(start);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    expect(binding.requests, ['start-forwarded-microphone']);
  });
}
