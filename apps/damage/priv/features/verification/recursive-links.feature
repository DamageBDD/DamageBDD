@verification @links
Feature: Check internal navigation

  Scenario: Readers can follow links up to two clicks from the home page
    Given I am using server "https://damagebdd.com"
    When I recursively check links from "/" to depth "2" with at most "50" requests
    Then there should be no broken links
