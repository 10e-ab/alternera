# alternera_resource_sdk

The resource package SDK: `use Alternera.Resource` declares an Ash resource
of reference data the proxy hosts, and the proxy builds its UI, REST API,
MCP tools and pipeline lookups from that definition. It depends on nothing
of the proxy; what it needs comes through `Alternera.Resource.Host`.
`docs/WRITING_RESOURCE_PLUGINS.md` in the proxy's repository is the guide.

## Licence

Licensed under the Apache License, Version 2.0 (`LICENSE`, `NOTICE`).
Alternera itself, the proxy this package plugs into, is under the Elastic
License 2.0.
