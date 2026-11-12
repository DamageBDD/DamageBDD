Feature: Contract-governed Jabber registration

  Background:
    Given I am using server "{{api_base}}"
    Given I set "Content-Type" header to "application/json"

  Scenario: Unauthenticated callers cannot create Jabber accounts
    Given I set "Authorization" header to "Bearer invalid-disposable-test-token"
    Given I set "Idempotency-Key" header to "{{registration_key}}"
    When I make a POST request to "/api/jabber/registrations"
      """
      {"localpart":"{{test_localpart}}"}
      """
    Then the response status must be "401"

  Scenario: Wallet registration returns an intent rather than a usable account
    Given I set "Authorization" header to "Bearer {{fresh_owner_token}}"
    Given I set "Idempotency-Key" header to "{{registration_key}}"
    When I make a POST request to "/api/jabber/registrations"
      """
      {"localpart":"{{test_localpart}}"}
      """
    Then the response status must be "200"
    Then the json at path "$.status" must be "signature_required"
    Then the json at path "$.effects" must be "not_applied"
    Then I store the JSON at path "$.intent_id" in "registration_intent_id"
    When I make a POST request to "/api/jabber/registrations"
      """
      {"localpart":"{{test_localpart}}"}
      """
    Then the response status must be "200"
    Then the json at path "$.intent_id" must be "{{registration_intent_id}}"

  Scenario: An idempotency key cannot be rebound to another identity
    Given I set "Authorization" header to "Bearer {{fresh_owner_token}}"
    Given I set "Idempotency-Key" header to "{{registration_key}}"
    When I make a POST request to "/api/jabber/registrations"
      """
      {"localpart":"{{test_localpart}}"}
      """
    Then the response status must be "200"
    When I make a POST request to "/api/jabber/registrations"
      """
      {"localpart":"{{other_localpart}}"}
      """
    Then the response status must be "409"
    Then the json at path "$.error.code" must be "IDEMPOTENCY_CONFLICT"
