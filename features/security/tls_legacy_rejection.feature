@security @tls @operator_enabled_legacy @concurrency_one
Feature: Observe rejection of legacy TLS using ordinary handshakes

  Scenario: Fail closed when legacy rejection cannot be established
    Given the TLS assessment target is "https://{{tls_host}}"
    When I collect the low impact TLS assessment
    Then I print the TLS assessment
    Then the TLS assessment must satisfy "web_baseline"
    Then the TLS assessment must satisfy "legacy_disabled"
