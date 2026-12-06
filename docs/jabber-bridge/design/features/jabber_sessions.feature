Feature: Jabber session issuance follows effective account policy

  Background:
    Given I am using server "{{api_base}}"
    Given I set "Content-Type" header to "application/json"

  Scenario: A suspended account cannot mint an XMPP credential
    Given I set "Authorization" header to "Bearer {{suspended_owner_token}}"
    When I make a POST request to "/api/jabber/sessions"
      """
      {}
      """
    Then the response status must be "403"
    Then the json at path "$.error.code" must be "JABBER_ACCOUNT_DISABLED"

  Scenario: A caller cannot supply another account as the session principal
    Given I set "Authorization" header to "Bearer {{active_owner_token}}"
    When I make a POST request to "/api/jabber/sessions"
      """
      {"owner":"ak_not_the_authenticated_owner"}
      """
    Then the response status must be "400"
    Then the json at path "$.error.code" must be "INVALID_REQUEST"
