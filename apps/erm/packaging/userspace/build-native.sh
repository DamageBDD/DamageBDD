#!/bin/sh
# Run from the erm_user profile, before Rebar copies ERM's priv directory.
set -eu
script=$(readlink -f -- "$0")
root=$(CDPATH= cd -- "$(dirname -- "$script")/../../../.." && pwd -P)
sh "$root/apps/erm/packaging/userspace/require-build-context.sh"
make -C "$root/apps/erm/c_src" -f Makefile.dm
# Report missing Robotics headers before assembling the release. Compile the
# helper once, directly into the selected relx output during desktop staging.
make -C "$root/apps/erm/c_src/apitor" check
# gtknode4 and the DPMS NIF use the parent's existing pc provider/port_specs.
