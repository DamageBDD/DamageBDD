@security @tls @post_quantum @low_impact @concurrency_one
Feature: Record TLS and post-quantum migration evidence without exploit probes

  Scenario: Observe one operator-authorized HTTPS origin
    Given the TLS assessment target is "https://{{tls_host}}"
    When I collect the low impact TLS assessment
    Then I print the TLS assessment
