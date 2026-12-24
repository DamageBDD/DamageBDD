#!/usr/bin/env bash
# Run the phone suites locally, without a device or administrative privileges.
set -euo pipefail
(( EUID )) || { echo 'Run phone tests as an ordinary user.' >&2; exit 77; }
cd "$(dirname "$0")"
command -v mkimage >/dev/null || { echo 'Install mkimage for the Pro tests.' >&2; exit 77; }
for suite in package power power_ui keys splash seat dm_boot boot_splash; do
    printf 'Running phone_%s\n' "$suite"
    bash "phone_$suite/run.sh"
done
