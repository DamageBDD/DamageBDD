Feature: Jabber bridge authentication and input boundaries

  Scenario: An unauthenticated request cannot create an account
    Given I am using server "{{api_base}}"
    Given I set "Content-Type" header to "application/json"
    When I make a POST request to "/api/jabber/registrations"
      """
      {"localpart":"disposable-alice"}
      """
    Then the response status must be "401"

  Scenario: Request JSON cannot impersonate another owner
    Given I am using server "{{api_base}}"
    Given I set "Content-Type" header to "application/json"
    Given I set "Authorization" header to "Bearer {{fixture_token}}"
    Given I set "Idempotency-Key" header to "{{forged_owner_key}}"
    When I make a POST request to "/api/jabber/registrations"
      """
      {"localpart":"disposable-alice","owner":"{{other_fixture_owner}}"}
      """
    Then the response status must be "400"
    Then the json at path "$.error.code" must be "FORBIDDEN_FIELD"

  Scenario: Reserved bot names cannot be registered
    Given I am using server "{{api_base}}"
    Given I set "Content-Type" header to "application/json"
    Given I set "Authorization" header to "Bearer {{fixture_token}}"
    Given I set "Idempotency-Key" header to "{{reserved_name_key}}"
    When I make a POST request to "/api/jabber/registrations"
      """
      {"localpart":"ecai"}
      """
    Then the response status must be "400"
    Then the json at path "$.error.code" must be "RESERVED_LOCALPART"

  Scenario: Another owner's conversation is not readable
    Given I am using server "{{api_base}}"
    Given I set "Authorization" header to "Bearer {{fixture_token}}"
    When I make a GET request to "/api/chat/conversations/{{other_fixture_conversation}}"
    Then the response status must be "404"
