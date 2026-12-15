@verification @security @node @observe @linux @node_admin
Feature: Verify the local SSH Fail2ban policy
  A node administrator checks the active SSH jail and installed filter on the executing node.

  Scenario: The active jail enforces the expected SSH ban policy and classifies journal events
    Then the SSH Fail2ban journal filter and ban policy must be active
    And the SSH policy file must select filter "sshd[mode=aggressive]"
    And the SSH jail must read the journal for unit "sshd.service" or process "sshd-session"
    And the SSH jail must ban after "5" matching failures from one IP within "600" seconds for "3600" seconds
    And the SSH jail must use the "nftables" ban action
    And the installed SSH filter must count "invalid user"
    And the installed SSH filter must count "key exchange negotiation failure"
    And the installed SSH filter must count "preauthentication disconnect"
    And the installed SSH filter must count "preauthentication timeout"
    And the installed SSH filter must count "invalid SSH banner"
    And the installed SSH filter must ignore "non-PQ key exchange warning"
    And the installed SSH filter must ignore "successful public-key login"
