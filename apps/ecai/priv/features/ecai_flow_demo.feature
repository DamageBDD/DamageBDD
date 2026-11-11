Feature: ECAI Flow deterministic sandbox checks
  # These steps run fixed fixtures only. They never execute submitted text.

  Scenario: Agent Payment Guard fixture
    Given the ECAI Flow fixture "payment-retry"
    When I replay the ECAI Flow fixture
    Then the ECAI Flow baseline exposes a failure
    And the ECAI Flow candidate passes its bounded checks

  Scenario: Food Rescue fixture
    Given the ECAI Flow fixture "food-recall"
    When I replay the ECAI Flow fixture
    Then the ECAI Flow baseline exposes a failure
    And the ECAI Flow candidate passes its bounded checks

  Scenario: EnergyFlex fixture
    Given the ECAI Flow fixture "energy-opt-out"
    When I replay the ECAI Flow fixture
    Then the ECAI Flow baseline exposes a failure
    And the ECAI Flow candidate passes its bounded checks

  Scenario: Logistics fixture
    Given the ECAI Flow fixture "logistics-freshness"
    When I replay the ECAI Flow fixture
    Then the ECAI Flow baseline exposes a failure
    And the ECAI Flow candidate passes its bounded checks
