import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'flow_api.dart';
import 'flow_app.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  const url = String.fromEnvironment('FLOW_API_URL', defaultValue: 'http://127.0.0.1:8787/ecai/flow/v1');
  // Release builds must use HTTPS. No certificate bypass exists.
  try {
    runApp(FlowApp(repository: FlowApi(url, allowLocalHttp: !kReleaseMode), endpoint: url));
  } on FlowException catch (e) {
    runApp(MaterialApp(home: Scaffold(body: SafeArea(child: Padding(
      padding: const EdgeInsets.all(28), child: SelectableText(
        'ECAI Flow configuration\n\n${e.code}\n\nBuild with --dart-define=FLOW_API_URL=https://YOUR_HOST/ecai/flow/v1'),
    )))));
  }
}
