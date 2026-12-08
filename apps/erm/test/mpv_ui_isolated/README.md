# ERM media UI startup tests

Run `./run.sh` with OTP on `PATH`. This compiles the production MPV frontend,
GTK controller, logical registry, and existing in-memory GTK backend in an
isolated directory. Only the MPV process owner is replaced; its fixture records
operations to verify that GTK recovery never loads, seeks, pauses, stops, or
restarts playback.

The suite exercises disabled GTK and missing distribution diagnostics, delayed
GTK startup, the real shipped player resource tree, close-before-ready behavior,
GTK restart recovery, transactional rollback after an invalid layout, and
idempotent show. It needs neither a display nor a network/socket permission.
It does not validate native GTK rendering, C-node networking, or real MPV IPC.
