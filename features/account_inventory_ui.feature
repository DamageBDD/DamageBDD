Feature: Account inventory UI is available without exposing account data

  Scenario: The public page explains approval-gated execution
    Given I am using server "{{inventory_base_url}}"
    When I make a GET request to "/inventory/"
    Then the response status must be "200"
    Then the response must contain text "Inventory controller"
    Then the response must contain text "NWC payments always require explicit approval"
