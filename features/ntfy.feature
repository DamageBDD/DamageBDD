@ntfy @integration
Feature: Native DamageBDD ntfy publishing and retained replay

  These checks require a dedicated damage-test topic and a scoped device token.
  Supply ntfy_server (the origin, without /ntfy or a trailing slash) and
  ntfy_publish_token through the existing protected execution context.
  Use a staging node: the feature publishes a real diagnostic notification.

  Background:
    Given I am using server "{{ntfy_server}}"
    Given I set "Authorization" header to "Bearer {{ntfy_publish_token}}"

  Scenario: Publish with Android-compatible metadata and replay it
    When I make a POST request to "/ntfy"
      """
      {"topic":"damage-test","title":"DamageBDD ntfy smoke test","message":"damagebdd-ntfy-smoke","priority":4,"tags":["test_tube","damagebdd"]}
      """
    Then the response status must be "200"
    Then the json at path "$.event" must be "message"
    Then the json at path "$.topic" must be "damage-test"
    When I make a GET request to "/ntfy/damage-test/json?poll=1&since=all"
    Then the response status must be "200"
    Then the response must contain text "damagebdd-ntfy-smoke"

  Scenario: Check the authenticated subscription before opening a stream
    When I make a GET request to "/ntfy/damage-test/auth"
    Then the response status must be "200"

  Scenario: An HTTP publisher cannot impersonate a system alert
    When I make a POST request to "/ntfy/damage-system"
      """
      This message must not be accepted.
      """
    Then the response status must be "403"

  Scenario: An invalid token cannot read retained messages
    Given I set "Authorization" header to "Bearer ntfy_invalid_not_a_valid_device_token"
    When I make a GET request to "/ntfy/damage-test/json?poll=1"
    Then the response status must be "401"
