# Controlling-terminal broker checks

Run `python3 apps/erm/test/tty_owner_isolated/test_tty_owner.py` from the project
root. The runner builds the real C implementation with warnings treated as errors.
It requires no installed ERM release, root privileges, X server, or PAM account.

The negative checks cover fixed argument shape, absent controlling terminal,
display/VT bounds, and public or symlinked authority files. The integration smoke
starts the broker under a pseudoterminal and substitutes a small fake Xorg and
BEAM driver. The driver starts the native client in a **new session**, reproducing
the Linux Erlang-port condition. The fake Xorg must still receive the broker's
original controlling terminal, session, foreground process group, and exact
authorized arguments. Its stdout, stderr and exit status must survive the proxy.

A separate PTY test includes the real C implementation and exercises its Xorg
fork function directly, without sockets. It verifies the controlling terminal,
session, foreground process group, exact arguments, and restoration of HOME and
working directory from the launcher marker. This check can run even when the
complete broker/client transport smoke must be skipped.

The smoke also checks one-Xorg-at-a-time behavior, VT mismatch rejection, cleanup
after the native client disconnects, reuse after cleanup, BEAM exit propagation,
Xorg reaping, and socket-directory removal. It skips these two integration tests
when the environment prohibits AF_UNIX sockets; this is an explicit limitation,
not evidence of a successful live login. Run the suite again on the target Linux
host before replacing its active display manager.
