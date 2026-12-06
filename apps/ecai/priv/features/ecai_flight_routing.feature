Feature: ECAI synthetic flight disruption recovery
  Routes are proposals for a bounded demonstration, never operational instructions.

  Scenario: Coastal corridor failures have inspectable alternatives
    Given the ECAI flight scenario "storm"
    When I evaluate the ECAI flight routes
    Then the ECAI flight proposals avoid closed corridors
    And the ECAI flight proposals replay exactly

  Scenario: Stale tracking must not produce a route
    Given the ECAI flight scenario "stale"
    When I evaluate the ECAI flight routes
    Then the ECAI flight plan blocks stale telemetry
    And the ECAI flight proposals replay exactly

  Scenario: Disconnected landing options remain visibly infeasible
    Given the ECAI flight scenario "isolated"
    When I evaluate the ECAI flight routes
    Then the ECAI flight plan has no feasible routes
    And the ECAI flight proposals replay exactly
