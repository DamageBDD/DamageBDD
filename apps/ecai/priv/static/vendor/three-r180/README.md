# Three.js r180 — pinned browser dependency

Source: <https://github.com/mrdoob/three.js/tree/r180>

Package: `three@0.180.0`, MIT license; see `LICENSE`.

These assets are served from the ECAI node. The demo does not request a public
CDN, analytics endpoint, remote font, or executable dependency at runtime.

Files were retrieved from `https://cdn.jsdelivr.net/npm/three@0.180.0/`:

| Local file | Package path | SHA-256 of local file |
|---|---|---|
| `three.module.min.js` | `build/three.module.min.js` | `e2b5ee6bccd38fd6d8a2428546b83c5f2426d84b152ef82be8055556e3b40eb6` |
| `three.core.min.js` | `build/three.core.min.js` | `61ba0df005b05991361d040d8ff670e1aadfd0ce7aeebd1fdb0725957a8957de` |
| `OrbitControls.js` | `examples/jsm/controls/OrbitControls.js` | `6c860c6b342200f8aef65493319c12bfb2d652107355b1d25eb2154371128391` |

The only upstream code modification is replacing the bare `from 'three'`
specifier in `OrbitControls.js` with `from './three.module.min.js'`. This allows
native browser modules without adding an import map to the existing dashboard.

The single-file preview optionally uses esbuild 0.25.12 during packaging.
Neither Node.js nor esbuild is required to run the deployed dashboard.
