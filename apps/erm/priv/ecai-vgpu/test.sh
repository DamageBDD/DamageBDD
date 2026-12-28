#!/bin/bash
set -euo pipefail
cd -- "$(dirname -- "$0")"
export PYTHONDONTWRITEBYTECODE=1

# Select the EGL vendor before GLVND enumerates other drivers. Keep these
# overrides local to the buffer interoperability test and its private host.
run_gl_test() {
    local manifest
    for manifest in /usr/share/glvnd/egl_vendor.d/50_mesa.json \
                    /etc/glvnd/egl_vendor.d/*mesa*.json \
                    /usr/share/glvnd/egl_vendor.d/*mesa*.json \
                    /usr/local/share/glvnd/egl_vendor.d/*mesa*.json; do
        [[ -f "$manifest" && -r "$manifest" ]] || continue
        printf 'GL test EGL manifest %s\n' "$manifest"
        __EGL_VENDOR_LIBRARY_FILENAMES="$manifest" \
            LIBGL_ALWAYS_SOFTWARE=1 GALLIUM_DRIVER=llvmpipe EGL_PLATFORM=surfaceless \
            python3 -B run.py ./build/gl-test
        return $?
    done
    echo 'GL test needs a readable Mesa EGL vendor manifest. On Arch check pacman -Qkk mesa libglvnd.' >&2
    return 1
}

if [[ $# -eq 1 && $1 == --gl-only ]]; then
    run_gl_test
    exit $?
fi
if [[ $# -ne 0 ]]; then
    echo 'Usage: bash test.sh [--gl-only]' >&2
    exit 2
fi

python3 tests/doom-launcher.py
python3 tests/erm_launch.py
python3 tests/fatbin_test.py
python3 -u tests/check.py
python3 run.py python3 tests/queries.py
python3 run.py python3 -u tests/sass_test.py
python3 tests/runtime.py
run_gl_test
python3 tests/port.py
python3 local.py --smoke
python3 local.py --verify
