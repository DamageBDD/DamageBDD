import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ecai_flow/flow_api.dart';

void main() {
  test('exact receipt bytes verify, but tampered display fields do not', () {
    final payload = {'receipt_id':'example','note':'A missing case was identified','authority':'none','signature':'none'};
    final text = jsonEncode(payload);
    final receipt = <String,dynamic>{...payload,'payload_json':text,'receipt_sha256':sha256.convert(utf8.encode(text)).toString()};
    expect(verifyEnvelope(receipt), isTrue);
    expect(verifyEnvelope({...receipt,'note':'Forged note'}), isFalse);
    expect(verifyEnvelope({...receipt,'payload_json':'$text '}), isFalse);
  });
  test('malformed receipt fails closed', () {
    expect(verifyEnvelope({'payload_json':'not-json','receipt_sha256':'00'}), isFalse);
  });
  test('remote cleartext API endpoints are rejected', () {
    expect(() => FlowApi('http://example.invalid/ecai/flow/v1'), throwsA(isA<FlowException>()));
    expect(() => FlowApi('http://example.invalid/ecai/flow/v1',allowLocalHttp:true), throwsA(isA<FlowException>()));
  });
  test('credentials in endpoint URLs are rejected', () {
    expect(() => FlowApi('https://user:password@example.invalid/ecai/flow/v1'), throwsA(isA<FlowException>()));
  });
  test('localhost HTTP must be explicitly enabled', () {
    expect(() => FlowApi('http://127.0.0.1:8787/ecai/flow/v1'), throwsA(isA<FlowException>()));
    final api = FlowApi('http://127.0.0.1:8787/ecai/flow/v1',allowLocalHttp:true);
    api.close();
  });
}
