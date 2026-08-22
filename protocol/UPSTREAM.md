# River protocol source

The River protocol XML files in this directory are vendored from the
upstream River source tarball used by Mere's `desktop/river` recipe:

- Repository: <https://codeberg.org/river/river>
- Tarball: `https://codeberg.org/river/river/archive/main.tar.gz`
- River version: `0.5.0~dev`
- Tarball blake3:
  `98b906a6acfe4a164eda2fe5c719ff2265e528962c2a8a43f6af8ec04a060e8e`
- Refreshed: 2026-06-22

Vendored files:

- `river-window-management-v1.xml`
- `river-xkb-bindings-v1.xml`
- `river-layer-shell-v1.xml`
- `river-input-management-v1.xml`
- `river-libinput-config-v1.xml`

Vendoring is intentional: Mere depends on the protocol contract, not
River's compositor implementation. Protocol updates should therefore be
explicit, reviewable changes — re-fetch the tarball, refresh the XML
files, update this file with the new tarball blake3, and note the
refresh date.

The XML files are MIT licensed. `LICENSE-MIT.txt` contains the license
text distributed by River.
