Feature: ECAI conversations preserve account and evidence boundaries

  Background:
    Given I am using server "{{api_base}}"
    Given I set "Content-Type" header to "application/json"
    Given I set "Authorization" header to "Bearer {{owner_a_token}}"

  Scenario: Another account's conversation is not readable
    When I make a GET request to "/api/chat/conversations/{{owner_b_conversation}}"
    Then the response status must be "404"
    Then the json at path "$.error.code" must be "CONVERSATION_NOT_FOUND"

  Scenario: Message JSON cannot override the authenticated principal
    Given I set "Idempotency-Key" header to "{{message_key}}"
    When I make a POST request to "/api/chat/conversations/{{owner_a_conversation}}/messages"
      """
      {"text":"Search my private corpus","owner":"ak_other_account"}
      """
    Then the response status must be "400"
    Then the json at path "$.error.code" must be "INVALID_REQUEST"

  Scenario: Knowledge-only retrieval with no evidence returns abstention
    When I make a GET request to "/api/chat/requests/{{complete_empty_knowledge_request}}"
    Then the response status must be "200"
    Then the json at path "$.status" must be "completed"
    Then the json at path "$.result.mode" must be "knowledge"
    Then the json at path "$.result.answer_type" must be "abstention"
