Feature: Verify the local Arch package installation
  Scenario: Check pacman and the installed dependency database
    Given I refresh the Arch package inventory
    Then the Arch package "pacman" is installed
    And the Arch package "pacman" requires "glibc"
    And the Arch package "pacman" has no missing files
    And the Arch package database is consistent
