# alternera_ui_kit

The proxy's look as function components a package can draw with no proxy
around: `AlterneraProxy.UIKit` holds `icon/1`, `callout/1`, `badge/1`,
`copy_button/1`, `disclosure/1` and `chart/1`. The proxy's own `<.callout>`,
`<.alternera_badge>` and `<.chart>` call these, so a package draws the same
markup as the proxy.

Both UI contracts are built on it: `alternera_plugin_editor` (a step's editor,
whose `AlterneraProxy.Plugin.Editor` delegates to it) and
`alternera_resource_ui` (a resource package's own UI). It depends on LiveView
alone and calls nothing of the proxy; `mix alternera.plugin_assets` always
lists its `lib` among the Tailwind sources and bundles its colocated hook.

The tests live in the proxy's `test/` tree
(`test/alternera_proxy/ui_kit_test.exs`).
