# Design records

Each file here records why something was built the way it was: the
problem, the options weighed, and what was decided, with the date it was
written. They are records, not documentation. The code has moved on since
many of them were written, and where a record and the code disagree, the
code is right. For how things work today, read the
[internals guide](../internals/) and the [user guide](../user/).

## The proxy and its pipelines

- [Who may call an API through the proxy](API_GATEWAY_AUTH_DESIGN.md)
- [Recording loss policy](WS_RECORDER_DROP_RETHINK.md)
- [Enforcing a step's timeout](STEP_TIMEOUT_ENFORCEMENT.md)
- [Streaming tenant settings](STREAMING_TENANT_SETTINGS.md)
- [A persistent pipeline store](PERSISTENT_STORE_DESIGN.md)
- [A synchronized pipeline store](SYNCHRONIZED_STORE_DESIGN.md)
- [A Set plugin](SET_PLUGIN_DESIGN.md)
- [Multi-instance deployment](MULTI_INSTANCE_DEPLOYMENT_PLAN.md)
- [System notifications](SYSTEM_NOTIFICATIONS.md)

## Plugins

- [Plugins developers can write](USER_PLUGINS_DESIGN.md)
- [Breaking the Location cycle](PLUGIN_SDK_DESIGN.md), the first step
  towards the plugin SDK
- [Plugins in other languages: research](EXTERNAL_PLUGINS_RESEARCH.md)

## The web application

- [Workbench](WORKBENCH_DESIGN.md)
- [Named Workbenches](WORKBENCH_SESSIONS_DESIGN.md)
- [A local AI assistant: research](LOCAL_AI_ASSISTANT_RESEARCH.md)

## Testing

- [Observatory in compiled mode](OBSERVATORY_COMPILED_MODE.md)
- [The `h2spec-forward` conformance suite](H2SPEC_FORWARD_PLAN.md)
- [HTTP Garden as a conformance suite](HTTP_GARDEN_PLAN.md)
- [`http-garden-forward`](HTTP_GARDEN_FORWARD_PLAN.md)

How the conformance suites run today is in
[CONFORMANCE_TESTING.md](../CONFORMANCE_TESTING.md).
