Fixtures in this directory are copied from
`OpenTimelineIO/otio-fcpx-xml-adapter` PR `#7` at commit
`20d9fa54141149c09d976f3520a8c29d8e5ad124`.

Source paths:
- `tests/sample_data/fcpx_transitions.fcpxml`
- `tests/sample_data/Test Library.fcpxmld/Info.fcpxml`

The upstream repository is Apache-2.0 licensed.

The fixtures use FCPXML 1.14. To run the integration tests from SpliceKit's root
with the matching adapter, activate a Python environment with `opentimelineio`
(tested with 0.18.1) and point it at the plugin manifest in a checkout of the
revision above. Set all three variables for the optional Swift integration
test, including when using a custom SwiftPM scratch path.

```sh
export OTIO_PLUGIN_MANIFEST_PATH="/path/to/otio-fcpx-xml-adapter/src/otio_fcpxml_adapter/plugin_manifest.json"
export SPLICEKIT_OTIO_PYTHON="$(command -v python3)"
export SPLICEKIT_OTIO_ADAPTER="$PWD/MCP/otio-adapter"
python3 -m unittest discover -s Tests -p test_otio_upstream_fixtures.py
swift test --package-path MCP --filter optionalOTIOAdapterImportsTransitionsThroughTheEditingBridge
```
