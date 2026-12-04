# alternera_plugin_sqs

The Amazon SQS pipeline plugin: a step sends a message to an SQS queue, or
receives, deletes or releases messages, in SQS's JSON protocol, each call
signed with AWS Signature Version 4. Receiving runs from a message
trigger, or from a pipeline a continuous trigger runs. It builds on `alternera_plugin_sdk` and
`alternera_plugin_editor` and calls nothing of the proxy: the call goes
through `Plugin.Provisional.Outbound` as a proxy user of the tenant, and
the secret access key is a tenant secret revealed with
`Plugin.Secret.reveal/3`.

It is shipped: `PluginRegistry` lists `Alternera.Plugins.Sqs` in
`@shipped`. `test/` checks the signer against the AWS SigV4 test-suite
vectors, the contract and the calls with the SDK's kit (`mix test`), and,
tagged `elasticmq`, a real round trip against ElasticMQ:

```bash
docker run -d --name alternera-elasticmq -p 9324:9324 softwaremill/elasticmq-native
mix test --only elasticmq
```

The user guide page is `docs/sqs.md` (`docs:`), the assistant's notes
`docs/guide.md` (`guide:`), and the internals chapter
`docs/internals.adoc`, included by `docs/internals/plugins.adoc`.

## Licence

Licensed under the Apache License, Version 2.0 (`LICENSE`, `NOTICE`).
Alternera itself, the proxy this package plugs into, is under the Elastic
License 2.0.
