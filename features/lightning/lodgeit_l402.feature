Feature: LodgeiT 1.7.9 public endpoints while wallet issuance is staged

  Background:
    Given I am using server "https://lightning.lodgeit.org"
    And I clear header "Authorization"
    And I clear header "Cookie"
    And I set "Cache-Control" header to "no-cache"
    And I set "Accept" header to "application/json"

  Scenario: The reviewed production build is running
    When I make a GET request to "/api/version"
    Then the response status must be "200"
    And the json at path "$.ok" must be "true"
    And the json at path "$.version.application" must be "damage"
    And the json at path "$.version.version" must be "1.7.9"
    And the json at path "$.version.release_version" must be "1.7.9"
    And the json at path "$.version.git_sha" must be "538a09689643e85dcb3a9edbbbbd9cb8ef795f9a"
    And the json at path "$.version.build_env" must be "prod"
    And the json at path "$.version.runtime_modified" must be "false"

  Scenario: Prometheus exposes HTTP, payment, execution and step metrics
    Given I set "Accept" header to "text/plain"
    When I make a GET request to "/metrics"
    Then the response status must be "200"
    And the response must contain text "damage_http_requests_total{"
    And the response must contain text "damage_l402_challenges_total "
    And the response must contain text "damage_l402_payments_total "
    And the response must contain text "damage_l402_received_msat_total "
    And the response must contain text "damage_l402_redemptions_total "
    And the response must contain text "damage_feature_executions_total{"
    And the response must contain text "success{ae_account="
    And the response must contain text "fail{ae_account="
    And the response must contain text "error{ae_account="
    And the response must contain text "notfound{ae_account="

  Scenario: The malformed commissioning link returns a client error in both forms
    When I make a GET request to "/reports/QmdF9f4SMWgyXIi5ZUxKfouCGHfC5SJvZ52AqbRdXmFd2"
    Then the response status must be "400"
    When I make a GET request to "/reports/QmdF9f4SMWgyXIi5ZUxKfouCGHfC5SJvZ52AqbRdXmFd2/report.html"
    Then the response status must be "400"

  Scenario: A JSON array fails mint validation with HTTP 400
    Given I set "Content-Type" header to "application/json"
    When I make a POST request to "/api/nwc/mint"
      """
      []
      """
    Then the response status must be "400"
    And the json at path "$.error" must be "INVALID_MINT_JSON"
    And the json at path "$.usable" must be "false"

  Scenario: The server-signed wallet route stays closed until operator acceptance
    Given I set "Content-Type" header to "application/json"
    When I make a POST request to "/api/nwc/mint"
      """
      {"max_single_sat":1,"max_total_sat":1}
      """
    Then the response status must be "503"
    And the json at path "$.error" must be "NWC_MINT_UNAVAILABLE"
    And the json at path "$.status" must be "mint_unavailable"
    And the json at path "$.reason" must be "new_wallet_acceptance_required"
    And the json at path "$.ledger_mode" must be "server_signed"
    And the json at path "$.usable" must be "false"
