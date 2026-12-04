# alternera_plugin_editor

What a plugin's step editor builds on: `Alternera.Plugin.Editor`, which
holds the way back to the pipeline editor, the props every step editor gets
and `<.icon>`. It is apart from `alternera_plugin_sdk` so that the runtime SDK
keeps Jason as its only dependency; a plugin that brings a step editor depends
on both.

A step editor is a LiveComponent, and the plugin's `editor/0` returns its
module. Tailwind scans `packages/*/lib`, so a utility class or a `hero-*` icon
named in a package is generated like one named in the proxy.

The tests live in the proxy's `test/` tree.
`test/alternera/plugin/sdk_dependencies_test.exs` holds the rule that
this package calls nothing of the proxy, and
`test/alternera_web/live/pipelines_live/plugin_editor_test.exs` keeps the
props equal to what the pipeline editor passes.

## Licence

Licensed under the Apache License, Version 2.0 (`LICENSE`, `NOTICE`).
Alternera itself, the proxy this package plugs into, is under the Elastic
License 2.0.
