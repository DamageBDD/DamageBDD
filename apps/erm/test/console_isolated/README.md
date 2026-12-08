# Local ERM console tests

Run the boundary and log rotation checks:

```sh
python3 apps/erm/test/console_isolated/test_console.py
```

To include a real Erlang VM, PTY and `run_erl`/`to_erl` attachment:

```sh
ERM_TEST_OTP_ROOT=/usr/lib/erlang python3 apps/erm/test/console_isolated/test_console.py
```

The native test boots an isolated clean release, evaluates inside the service
VM, checks that Ctrl-D leaves that VM alive and preserves its state, rejects a
second service owner, and follows a service restart into a new VM. It requires
PTYs and FIFO support, but no distribution/EPMD/network sockets or running
systemd manager. It never operates on an installed ERM service.
