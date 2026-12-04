# alternera_plugin_anypoint_mq

The Anypoint MQ pipeline plugin: a step publishes a message to an Anypoint
MQ queue or exchange, or consumes, acknowledges (ack) or releases (nack)
messages, through the broker's REST API. Consuming runs from a message
trigger, or from a pipeline a continuous trigger runs. It builds on `alternera_plugin_sdk` and
`alternera_plugin_editor` and calls nothing of the proxy: the broker call
goes through `Plugin.Provisional.Outbound` as a proxy user of the tenant,
and the auth profile's token through `Plugin.Provisional.Credentials`.

It is shipped: `PluginRegistry` lists `Alternera.Plugins.AnypointMq`
in `@shipped`. `test/` checks the contract and the broker calls with the
SDK's kit (`mix test`).

The user guide page is `docs/anypoint_mq.md` (`docs:`), the assistant's
notes `docs/guide.md` (`guide:`), and the internals chapter
`docs/internals.adoc`, included by `docs/internals/plugins.adoc`.

## Licence

Licensed under the Apache License, Version 2.0 (`LICENSE`, `NOTICE`).
Alternera itself, the proxy this package plugs into, is under the Elastic
License 2.0.
