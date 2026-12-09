@security @tls @post_quantum @low_impact @concurrency_one
Feature: Require certificate hygiene and authenticated hybrid ML-KEM key exchange

  Scenario: Gate a migration-ready endpoint using one collected report
    Given the TLS assessment target is "https://{{tls_host}}"
    When I collect the low impact TLS assessment
    Then I print the TLS assessment
    Then the TLS assessment must satisfy "web_baseline"
    Then the TLS assessment must satisfy "pq_transport"
    Then the TLS assessment must satisfy "renewal"
