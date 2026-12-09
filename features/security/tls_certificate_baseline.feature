@security @tls @certificates @low_impact @concurrency_one
Feature: Enforce baseline certificate and TLS configuration policy

  Scenario: Validate the selected public endpoint and retain evidence
    Given the TLS assessment target is "https://{{tls_host}}"
    When I collect the low impact TLS assessment
    Then I print the TLS assessment
    Then the TLS assessment must satisfy "web_baseline"
    Then the TLS assessment must satisfy "renewal"
