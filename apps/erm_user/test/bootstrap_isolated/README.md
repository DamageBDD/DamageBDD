# Userspace bootstrap validation

Run from the repository root with OTP, EUnit, Python 3 and the actual compiled
JSX dependency:

```sh
ERM_TEST_JSX_EBIN=/path/to/jsx/ebin \
  sh apps/erm_user/test/bootstrap_isolated/run.sh
```

The runner compiles the real userspace modules with `-Werror` and runs the
restored bridge/credential EUnit tests against real JSX. Bootstrap checks use
the package's actual application resources and `config/erm-user.sys.config`.
They verify explicit user overrides, GTK/distribution compatibility errors,
fresh private cookies, home restoration, preserved credentials, and MPV socket
placement outside the service-owned runtime directory.

A real child process also verifies that `ROOTDIR`, `BINDIR`, `EMU` and
`PROGNAME` are removed before desktop workers start, while the running VM's
root, code path and private cookie-home boot argument stay intact. Desktop
variables, proxy configuration and user compiler options are preserved. A
second child-process check observes the real `erlexec` ERTS prefix in `PATH`,
then verifies that preparation restores the launcher's exact desktop `PATH`
(including spaces and entry order) and removes the temporary path marker.

The distribution test runs its own foreground EPMD on an ephemeral loopback
port and boots a real ERM userspace configuration VM. Two separate Erlang VMs
using the private cookie then attempt to connect: the configured GTK node name
succeeds and an unapproved node name fails. This tests the actual OTP handshake
and allow-list, without claiming to start GTK or the native C-node. The test
does not modify the user's EPMD, desktop, system services, or credentials.
All owned VMs and the private EPMD are stopped at cleanup. AF_INET-unavailable
environments report an explicit skip for the network-dependent tests.
