# alternera_plugin_sdk

What a pipeline plugin builds on: the `Alternera.Plugin` behaviour and
the shared step modules under it. The proxy depends on this package and this
package depends on nothing of the proxy, so a plugin in a Mix project of its
own can depend on it too. Its own dependencies are `jason`, and `jsv` and
`json_xema` for the JSON Schema checks (`Plugin.Provisional.JsonSchema`).

What the SDK needs from the application it runs in comes through
`Alternera.Plugin.Host`:

    config :alternera_plugin_sdk, :host, MyApp.PluginHost

The tests live in the proxy's `test/` tree for now, since they run plugins
through the pipelines. `test/alternera/plugin/sdk_dependencies_test.exs`
holds the rule that this package calls nothing of the proxy.

## Licence

Licensed under the Apache License, Version 2.0 (`LICENSE`, `NOTICE`).
Alternera itself, the proxy this package plugs into, is under the Elastic
License 2.0.
