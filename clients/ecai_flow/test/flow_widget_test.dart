import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ecai_flow/flow_api.dart';
import 'package:ecai_flow/flow_app.dart';

class FakeRepository implements FlowRepository {
  final bundle = const Bundle({
    'id':'payment-retry','mission':'Agent Payment Guard','title':'A retry should not charge twice.',
    'bundle_sha256':'fixture-digest','summary':'Inspect a bounded retry example.',
    'before':'Another debit.','after':'No additional debit.','given':'a paid request',
    'when':'the request is repeated','then':'no additional debit occurs',
    'question':'What about concurrency?','limitations':['Only fixed examples are checked.'],
    'patch':'- duplicate\n+ deduplicate','feature':'Feature: Sandbox',
    'runner_version':'flow-fixture-v1','policy_version':'demo-review-v1','cases':[]});
  @override Future<List<Bundle>> loadBundles() async => [bundle];
  @override Future<Session> startSession(int budget) async => Session({'budget':budget,'contribution_count':0,'complete':false,'receipts':[]});
  @override Future<Run> replay(Bundle bundle) async => const Run({'run_id':'run-1','run_sha256':'run-digest',
    'all_candidate_passed':true,'candidate_passed':1,'total':1,'engine':'test-fixture','checks':[]});
  @override Future<Session> contribute(Bundle bundle,String kind,String note,{Json? scenario,Run? run,bool acknowledge=false}) async =>
    const Session({'budget':1,'contribution_count':1,'complete':true,'receipts':[]});
  @override void close() {}
}
void main() {
  testWidgets('mobile landing has a finite session and no layout exception', (tester) async {
    tester.view.physicalSize = const Size(390,844); tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize); addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(FlowApp(repository:FakeRepository())); await tester.pumpAndSettle();
    expect(find.text('Scroll less.\nMake something better.'), findsOneWidget);
    expect(find.text('Start sandbox session'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
  testWidgets('practice review stays disabled until a fixed replay completes', (tester) async {
    await tester.pumpWidget(FlowApp(repository:FakeRepository())); await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Start sandbox session'));
    await tester.tap(find.text('Start sandbox session')); await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Inspect evidence'));
    await tester.tap(find.text('Inspect evidence')); await tester.pumpAndSettle();
    final review = find.widgetWithText(FilledButton,'Practice review');
    expect(tester.widget<FilledButton>(review).onPressed, isNull);
    await tester.ensureVisible(find.text('Run fixed checks'));
    await tester.tap(find.text('Run fixed checks')); await tester.pumpAndSettle();
    expect(tester.widget<FilledButton>(review).onPressed, isNotNull);
    expect(tester.takeException(), isNull);
  });
}
