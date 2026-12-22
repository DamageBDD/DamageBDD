Feature: Robotics Lab local simulation
  Scenario: Traffic light
    Given a simulated Apitor lab
    When I set Apitor lights to "red"
    When I wait in the robotics lab for 500 ms
    When I set Apitor lights to "green"
    Then the simulated Apitor motors are stopped

  Scenario: A bounded pulse
    Given a simulated Apitor lab
    When I pulse Apitor motor 1 direction 2 speed 1 for 500 ms
    When I stop Apitor motors
    Then the simulated Apitor motors are stopped
