#!/bin/sh
# rebar3_pkg/FPM after-install hook; package-manager arguments are not commands.
set -eu
exec /opt/erm-user/bin/erm-setup post-install
