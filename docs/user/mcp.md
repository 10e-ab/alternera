---
title: Using MCP
section: Programmatic access
order: 61
summary: Let an AI assistant search traffic and manage tests, pipelines and settings through the Model Context Protocol server.
verified: "0.9.0"
---

The web application serves an MCP (Model Context Protocol) server at
`/mcp`. An assistant connected to it can search recorded traffic, read
bodies, create and update tests and pipelines, change tenant settings,
and manage certificates and members: the operations the UI offers, as
tools with typed arguments. This page covers connecting a client, how a
key's tenant and role apply, and the tools that take more than one
call: saved searches, building a pipeline, and editing and reviewing
alongside the people in the UI.

## Connecting a client

The transport is streamable HTTP: the client sends JSON-RPC over `POST
/mcp`, may open `GET /mcp` for server events, and `DELETE /mcp` ends a
session. The server states protocol version `2024-11-05`. Every request
carries an API key ([API keys](api.md#api-keys)) as a bearer token.

A client needs the URL and the header. Most take them in a JSON file
like this:

```json
{
  "mcpServers": {
    "alternera": {
      "type": "http",
      "url": "http://localhost:4000/mcp",
      "headers": {"Authorization": "Bearer apikey_..."}
    }
  }
}
```

A client that expands a variable such as `${MCP_API_KEY}` in the header
does so when it connects, so the variable must be set for the process
that starts the client; an app launched from the desktop does not read
your shell profile. When it is missing, the literal text is sent and
the connection is refused. Put the key in the configuration unless you
can guarantee the environment.

To check the connection without a client, list the tools directly:

```bash
curl -X POST http://localhost:4000/mcp \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer apikey_..." \
  -d '{"jsonrpc": "2.0", "method": "tools/list", "id": 1}'
```

Some clients send a tool call's `input` as a JSON string instead of an
object; the server accepts both.

## Authentication

The key in `Authorization: Bearer` is the whole identity: it names the
user who created it, carries a **Role** and is either bound to one
tenant or, for super admins, tenant-less. Successful authentications are
cached for up to a minute so the request bursts MCP clients make do not
hit the database each time. Revoking, re-roling or deleting a key,
disabling or deleting its owner, giving its owner a temporary password,
and the key's own expiry all take effect at once.

Which tenant a tool works in is resolved per request:

1. A tenant-bound key is pinned to its tenant and cannot switch.
2. A super-admin key uses the session's tenant if one was chosen,
   otherwise the key's **Default Tenant**, otherwise the user's current
   tenant or first enabled membership.
3. A disabled tenant is never used as context. A key bound to it, or to a
   tenant its owner no longer belongs to, is refused with `403`. A
   super-admin key goes on with no tenant, and tenant-scoped tools fail
   with their missing-tenant error rather than operating on it.

The session tools `list_my_tenants`, `get_current_tenant` and
`switch_tenant` let a super-admin key move between tenants
(`switch_tenant` is gated by `multi_tenant` and refused without it with
"Tenant switching requires a license"). The choice is remembered per MCP
session (the `mcp-session-id` header the client sends) until the client
ends the session or it has been idle for four hours. An instance
remembers up to 10,000 live sessions; past that, `switch_tenant` on a
new session fails with "the MCP session store is full". Set **Default
Tenant** when [generating the key](app:/settings?settings_tab=api) so
the assistant starts in the right place.

## Tools

The full list, with every argument, is generated from the code on
[MCP tools](reference-mcp-tools.md). The groups and who may use them:

| Group                     | Examples                                                                         | Role needed                                  |
|---------------------------|----------------------------------------------------------------------------------|----------------------------------------------|
| Proxy traffic             | `search_http_proxy_logs`, `get_http_traffic_timeline`, `get_http_exchange_body`  | Any tenant role                              |
| Saved searches            | `describe_search_fields`, `list_saved_searches`, `create_saved_search`, `run_saved_search` | Any tenant role; changes only your own searches |
| Resource searches         | `describe_resource_search_fields`, `list_resource_saved_searches`, `create_resource_saved_search`, `run_resource_saved_search` | Any tenant role; changes only your own searches |
| Tests                     | `list_tests`, `get_test_guide`, `create_test`, `create_test_from_exchange`, `grep_tests`, `lint_tests`, `save_test_changes` | Writes need `developer` or above            |
| Pipeline tests            | `list_pipeline_tests`, `create_pipeline_test`, `run_pipeline_tests`, `set_pipeline_test_schedule` | Reads any role; writes and runs `developer` or above |
| Pipeline releases         | `list_pipeline_releases`, `create_pipeline_release`, `activate_pipeline_release` (`environment_id` for one environment), `promote_pipeline_release`, `roll_back_pipeline_release`, `list_environments`, `export_pipeline_release`, `discard_pipeline_release`, `set_pipeline_release_control` | Reads any role; writes `developer` or above; `set_pipeline_release_control` changes a tenant setting and needs `tenant_admin` |
| Pipelines                 | `list_pipelines`, `grep_pipelines`, `find_pipeline_references`, `lint_pipelines`, `check_pipeline_changes`, `rename_in_pipelines`, `replace_in_pipelines`, `extract_pipeline`, `inline_pipeline`, `save_pipeline_changes`, `create_pipeline_tests_from_traffic`, `explain_exchange_performance`, `get_pipeline_performance`, `find_costly_exchanges`, `compare_traffic_with_pipeline`, `get_pipeline_guide`, `describe_pipelines`, `list_pipeline_plugins`, `get_pipeline_text`, `check_pipeline_text`, `validate_pipeline`, `preview_pipeline`, `match_test_pipelines`, `create_pipeline`, `save_pipeline_text`, `run_pipeline_step`, `compile_pipelines`, `list_recipes`, `save_recipe`, `delete_recipe` | Reads any role; writes, `run_pipeline_step`, a `preview_pipeline` given steps (rather than a saved pipeline as it is) `compare_traffic_with_pipeline` and `create_pipeline_tests_from_traffic` `developer` or above |
| Simulations               | `list_simulations`, `get_simulation`, `list_saved_requests`, `save_simulation`, `start_simulation`, `stop_simulation_run`, `list_simulation_runs`, `get_simulation_run` | Reads any role; writes, starting and stopping `developer` or above. Only while the tenant has **Simulator** on |
| Migrations                | `list_migrations`, `get_migration`, `create_migration`, `update_migration`, `compare_migration`, `decide_migration_differences`, `switch_migration` | Reads any role; writes and `compare_migration` `developer` or above; the values that differ `developer` or above |
| Stores                    | `list_stores`, `list_store_keys`, `get_store_entry`, `clear_store`, `update_store_config` | Reads any role; writes `developer` or above; `secret` in `update_store_config` takes `tenant_admin` |
| Tenant settings           | `get_tenant_settings`, one `update_tenant_<group>` tool per settings group       | Reads any role; writes `tenant_admin`        |
| Certificates              | `list_tenant_certificates`, `create_upstream_client_cert`, `generate_proxy_client_cert` | Reads any role; writes `tenant_admin`   |
| API definitions and drift fixes | `list_api_definitions`, `get_api_definition`, `generate_api_definition`, `infer_api_definition`, `get_api_definition_drift`, `check_api_definition_traffic`, `get_api_definition_drift_fixes`, `check_api_definition_drift_fixes`, `list_api_definition_releases`, `save_api_definition`, `import_api_definition`, `add_pipeline_to_api_definition`, `apply_api_definition_drift_fixes`, `release_api_definition`, `make_api_definition_version_active`, `delete_api_definition` | Reads, generating, inferring and checking any role; from `save_api_definition` on `developer` or above |
| API examples              | `list_api_examples`, `get_api_example`, `generate_api_example`, `save_api_example`, `delete_api_example` | Reads and `generate_api_example` any role; `save_api_example` and `delete_api_example` `developer` or above |
| Schemas                   | `list_schemas`, `get_schema`, `format_yaml`, `save_schema`, `delete_schema`      | Reads and `format_yaml` any role; writes `developer` or above |
| Pipeline triggers         | `list_pipeline_triggers`, `get_pipeline_trigger`, `save_pipeline_trigger`, `delete_pipeline_trigger`, `run_pipeline_trigger_now` | Reads any role; writes and `run_pipeline_trigger_now` `developer` or above |
| Systems                   | `list_systems`, `get_system`, `get_system_traffic`, `list_unassigned_hosts`, `create_system`, `update_system`, `delete_system`, `add_system_endpoint`, `update_system_endpoint`, `delete_system_endpoint`, `dismiss_hosts`, `restore_hosts` | Reads any role; writes `developer` or above |
| Specs                     | `list_specs`, `get_spec`, `save_spec`, `save_spec_scenario`, `remove_spec_scenario`, `ask_about_spec_scenario`, `get_spec_history`, `undo_spec_change`, `link_spec`, `unlink_spec`, `save_spec_flow`, `remove_spec_flow`, `save_spec_data`, `remove_spec_data`, `delete_spec`, `link_scenario_test`, `unlink_scenario_test` | Reads any role; writes `developer` or above. `link_spec` gives a system one of the six roles a request's systems have (`sends`, `receives`, `sends_receives`, `looked_up`, `between`, `other`). `save_spec_flow` and `save_spec_data` write the spec's landscape: a flow between systems the spec links to, with the pipeline that runs it, and a row of the data that moves; `get_spec` returns both. An entry of `get_spec_history` that a built request brought has `reason`, the request's id and title. `unlink_spec` of a pipeline whose tests prove scenarios, or of a system that flows or data rows use, first lists what would go and unlinks only with `confirm` |
| People                    | `list_people`, `get_person`, `create_person`, `update_person`, `delete_person`, `set_person_part` | Reads any role; writes `tenant_admin`, but `set_person_part`, a person's part in a system, `developer` or above |
| Requests                  | `list_request_types`, `get_request_type`, `save_request_type`, `archive_request_type`, `copy_request_type`, `list_requests`, `get_request`, `create_request`, `update_request`, `submit_request`, `delete_request`, `list_request_changes`, `change_request_status`, `assign_request`, `link_request`, `unlink_request`, `create_pipeline_draft`, `discard_pipeline_draft` | Reads any role; a member starts, drafts, submits and changes their own requests, and deletes their own draft; the rest `developer` or above. `create_request` was called `start_request`, `create_pipeline_draft` `start_request_draft` and `discard_pipeline_draft` `discard_request_draft`: a client that still calls one by that name, with the arguments it had then, reaches it. It takes `spec` (a spec's id or name) for a request that changes that spec: it starts with the spec's systems, flows and data rows, and `get_request` returns the spec. A flow and a data row carry an `id`; one sent back without it keeps the id of the row of the same name. `update_request` writes a change at once and keeps it in the request's history, the assistant's too (`starts_on` makes a coming change); `list_request_changes` lists the history, the builds and the coming changes. `get_request` returns `flow`, the steps of [Next step](work.md#build) with what each takes, and, to whoever builds the request, `plan`. See [Changing a pipeline for a request](#changing-a-pipeline-for-a-request) |
| Conversation and documents | `list_messages`, `add_message`, `suggest_answers`, `list_documents`, `read_document`, `write_page` | Any role reads and adds; suggestions (with `starts_on` for a change from a day) wait for a person to apply them; the assistant in Alternera changes the request itself instead |
| Alerts                    | `list_alerts`, `get_alert`, `raise_alert`, `update_alert`, `alert_rules`, `own_alert_rules`, `save_own_alert_rule`, `search_solved_before`, `get_solved_before`, `draft_solved_before` | Any role reads, raises and works on alerts and drafts Solved before entries; changing a rule or an own rule needs a tenant admin; with `request` and `pipeline_id` a developer changes an own rule in the request's draft |
| Tasks and building        | `list_tasks`, `add_task`, `update_task`, `start_task`, `finish_task`, `plan_request` | Any role keeps the task list; `start_task` and `finish_task` only from an assistant conversation, on a task given to the assistant; `plan_request` `developer` or above: it writes the `analysis`, the plan (`decisions`) and that no tasks are needed (`no_tasks`), and never marks the plan as reviewed |
| Usage plans and client usage | `list_usage_plans`, `get_client_usage`, `create_usage_plan`, `update_usage_plan`, `delete_usage_plan`, `reset_client_usage` | Reads any role; writes and `reset_client_usage` `tenant_admin` |
| Trusted issuers and client sign-in | `list_trusted_issuers`, `create_trusted_issuer`, `update_trusted_issuer`, `delete_trusted_issuer`, `list_client_jwt_subjects`, `create_client_jwt_subject`, `delete_client_jwt_subject`, `get_token_signing_keys`, `rotate_token_signing_key` | `tenant_admin`, the reads too |
| Clients' API keys     | `list_client_api_keys`, `create_client_api_key`, `add_client_secret`, `update_client_api_key`, `delete_client_api_key` | `developer` or above, the list too |
| Members, clients, auth profiles | `add_tenant_member`, `create_client`, `create_auth_profile`                   | Reads any role; writes `tenant_admin`        |
| Variables                 | `list_variables`, `create_variable`, `update_variable`, `delete_variable`        | Reads any role; writes `developer` or above |
| Reverse proxy             | `list_reverse_sites`, `create_reverse_site`, `upload_server_certificate`         | Reads any role; writes `tenant_admin`        |
| Version history, export and import | `list_test_versions`, `compare_versions`, `export_all`, `export_record` (one recipe, schema, API definition, spec, request, system or person), `import_apply` | Any tenant role; `import_apply` `developer` or above, each record written under its own rule |
| Observability and metrics | `search_websocket_sessions`, `search_inbound_connections`, `get_pool_stats`, `list_notifications` | Reads any role; `acknowledge_notification` and `trigger_data_cleanup` `tenant_admin` |
| User guide                | `list_user_docs`, `search_user_docs`, `get_user_doc`                             | Any tenant role                              |
| Session                   | `list_my_tenants`, `get_current_tenant`, `switch_tenant`                         | Any key; see [Authentication](#authentication) |
| Trusted roots, tenant     | `get_tenant_trust`, `set_tenant_root_trusted`, `set_tenant_trust_options`, `block_certificate_for_tenant`, `unblock_certificate_for_tenant` | Reads any role; writes `tenant_admin` |
| Installation admin        | `search_users`, `create_user`, `list_tenants`, `create_tenant`, `delete_tenant`, `list_trusted_roots`, `block_certificate`, `apply_trusted_roots_update` | `super_admin`                                |

`log_viewer` reads; `developer` also exports, and writes tests, pipeline tests,
variables, pipelines and what belongs to them (releases, recipes,
schemas, triggers, stores, API definitions and their examples), systems,
requests and tasks; `tenant_admin` also changes the tenant's
configuration, its environments, its people and its certificates; `super_admin`
passes every check. Tools run as the key's user with the key's role, through
the same authorization policies the UI and the JSON:API enforce, and a
key acts with the lower of its own role and the role its owner holds in
the tenant now
([which role is asked](members-and-clients.md#which-role-is-asked));
a key whose owner has no enabled membership in the key's tenant gets no
tenant, so its tools fail with their missing-tenant error. The same
capabilities on the other surfaces are compared under
[what each role may do](members-and-clients.md#what-each-role-may-do).

A tool the role may not call returns an error naming the missing
permission rather than silently doing less. A refused or failed call
comes back as a tool error carrying the reason (`Pipeline not found`, a
policy refusal, a validation message). Every change is attributed to
the key's user, so
[version history](tests.md#history) reads the same whether a change came
from the UI or from an assistant. A pipeline or test version also keeps
the key's name, and an editor open on that document names the key under
**Saved outside this editor**.

The traffic and test tools, `list_pipeline_executions`,
`preview_pipeline` and `preview_editing_draft` return [masked](recording.md#masking) values
masked unless the key may see them
([who that is](recording.md#who-sees-the-recorded-values)).

### Gated tools

A tool that belongs to a gated feature is refused without it, whatever
the role: `compile_pipelines` and `activate_compiled_pipelines` with a
version (`compiled_pipelines`), `add_tenant_member` and
`update_member_role` (`multi_tenant`, and `masking_access` as well when
they set `view_unmasked`), the `list_*_versions` tools and
`compare_versions` (`version_history`), `create_user` (`multi_user`),
`update_store_config` making a store synchronized or persistent
(`synchronized_store`, `persistent_store`), `update_client` with
a `mock_version` or `spy_version` (`compiled_clients`), and
`activate_pipeline_release` and `roll_back_pipeline_release` with an
`environment_id` (`environments`). `promote_pipeline_release` is not
refused: without `environments` the order holds no named environment,
so it goes to the default one, which needs release control. What undoes
a gated feature stays open:
`deactivate_compiled_pipelines` and `activate_compiled_pipelines` with a
null version, so a tenant can always return to interpreted matching;
`update_client` with `clear_version_pins`, which unpins the named
kinds (`mock`, `spy`).

The settings tools are the one exception: without `rate_limiting`,
`update_tenant_rate_limits` is refused whenever it sets anything other
than a default ("Rate limiting requires a license"), while the other
`update_tenant_<group>` tools drop their gated fields (per-table
retention and the cleanup cadence, the staleness knobs,
`allow_filter_on_masked_data`) and
apply the rest, as described under
[gated groups](tenant-settings.md#gated-groups-and-a-licence-lapse).

### Reading and editing resources [pro]

Eight tools work with the records of [resources](resources.md), and seven
more with their searches (below), each resource named
`<package>.<resource>` (`finance.currency`):

- `list_resources` lists the resources this installation has, with their
  fields, their calculations and the actions their definition opens to
  MCP.
- `query_resource_records` lists records: `filter` maps a field to a value,
  or to `{"op": …, "value": …}` with `eq`, `not_eq`, `contains` (text,
  ignoring case), `gt`, `gte`, `lt` or `lte`, every condition of it
  required; `query` is an advanced search and `search` a simple one, as on
  the page (below); `sort` is a list such as `["-code"]`; `limit` is at
  most 200 and `offset` pages.
- `get_resource_record`, `update_resource_record` and
  `delete_resource_record` take a record's `id` or its `key`, the value of
  the resource's lookup key; `create_resource_record` and
  `update_resource_record` take the `fields` to set.
- `list_resource_changes` lists what changed in a resource's records,
  newest first: each change's record, action, time, who made it and each
  field's old and new value, as **History** shows them. Give `id` or `key`
  for one record (a deleted record by its `id`), `since` (a date or date
  and time) for recent changes only, and `limit` (at most 200).
- `run_resource_calculation` runs one of a resource's calculations (a
  currency conversion, say) with `input`, argument name to value, and
  answers its `result`. It reads records and changes none.

A resource's definition says which of these actions MCP may run; any other
is refused with `not_exposed`, which names what the resource does allow.
A refused write names each field and its error, and a delete while other
records refer to the record is refused with `restricted`, naming them. The
tools work in the session's tenant: any role reads, writing needs
`tenant_admin`. Without the `resources` gate, or with no resource package
in the build, the eight tools are not listed; nor are they on an
instance that gained the gate after it started, until it restarts.

### Searching resources [pro]

The **Search** of a resource on [**Resources**](app:/resources) is open to
MCP too, simple and advanced, and so are its saved searches:

- `describe_resource_search_fields` names a resource's fields, the
  operators each takes and what its value is (text, a number, a date, one
  of a list of values, or the lookup key of the record a reference names),
  the fields a simple search looks in by default, and the shape of an
  advanced search.
- `query_resource_records` runs either without saving it. `search` is the
  simple search: a text looked for in the fields `search_in` names (by
  default the lookup key and the text columns), any of them matching. A
  field in `search_in` the resource does not have is refused with
  `invalid`, and so is `search_in` without a `search`.
  `query` is the advanced search, the same tree as the page's query
  builder, with `and` or `or` groups that can be turned round with `not`
  and nested to any depth:

  ```json
  {"combinator": "or",
   "conditions": [{"field": "name", "operator": "starts_with", "value": "kr"}],
   "groups": [{"combinator": "and", "not": true,
               "conditions": [{"field": "decimals", "operator": "gt", "value": "2"}]}]}
  ```

  Only a group is turned round: to negate one condition, put it in a group
  of its own with `"not": true` (a saved search keeps a condition given
  `"not"` that way, which is how the page shows it). A list value, for
  `in` and `not_in`, is a list of values, none holding a comma. A
  condition with an empty value, or with `"enabled": false`, is left out,
  as on the page. A field the resource does not have, an operator the field
  does not take or a value it cannot read is refused with `invalid`, which
  names each such condition. `filter` still applies on top of either; a
  `query` and a `search` together are refused. `sort` lists fields
  (`"-code"` for descending); a reference sorts by the code of the record
  it names, under the name the tool lists it by (`quote_currency_code`),
  and a name that is not a field is refused with `invalid`.
- `create_resource_saved_search` saves either search under a name, with a
  `sort` of one field, as a column heading on the page sorts, and checks
  it as `query_resource_records` does first. It is stored as the page stores it, so it is listed under
  **Load** on the resource's **Search** and opens there; a search saved on
  the page runs over MCP the same way. `get_resource_saved_search` returns
  it with a link that opens it on the page, and
  `list_resource_saved_searches` lists yours and the shared ones, of one
  resource or of all.
- `run_resource_saved_search` returns the records it matches, as
  `query_resource_records` does, in its sort, with `limit` and `offset`.
- `update_resource_saved_search` changes only what it is given: a `query`
  makes it an advanced search and a `search` a simple one.
  `delete_resource_saved_search` removes it.

As with the traffic searches, any tenant role may save a search, only the
person who saved it may change or delete it, and `shared: true` needs the
`multi_tenant` feature. The two sets of tools keep apart: the
`*_saved_search` tools never list or run a resource's search, and these
never a traffic one. Every tool but the delete needs the `resources` gate,
and every one but the list and the delete needs the resource to open
`read` to MCP, so a search of a resource package since removed is still
listed and can still be deleted. They are listed only where the resource
tools are.

### Changing tenant settings

An `update_tenant_<group>` tool changes only the fields the call names.
A field set to `null` is cleared where an empty field has a meaning of
its own: no limit for a rate limit or the connection quota, the global
default for the pool and storage tuning, the cleanup cadence and the
monitor scan cap. On any other field a `null` is ignored.

### Saving a search

The saved-search tools work on the same [saved searches](search.md#saved-searches)
as the **Save** and **Load** buttons on [**Search**](app:/search),
so a search an assistant saves is listed under **Load** and runs there like
one saved by hand. A search is the condition tree of the advanced filters,
written as JSON:

```json
{"combinator": "and",
 "conditions": [{"field": "status_code", "operator": "gte", "value": "500"}],
 "groups": [{"combinator": "or",
             "conditions": [{"field": "method", "operator": "eq", "value": "POST"},
                            {"field": "method", "operator": "eq", "value": "PUT"}]}]}
```

`describe_search_fields` names, for one traffic type (`http`,
`websocket_sessions`, `websocket_messages`, `inbound_connections`,
`outbound_connections`, `ssl_errors`, `pipeline_executions`), every field, the operators it takes,
the values an enum field allows and the shape its value has.
`create_saved_search` and `update_saved_search` refuse a tree that names an
unknown field, an operator the field does not take, a value outside the
field's list or groups nested more than eight levels deep, and the error
names where in the tree the problem is (for example
`groups.0.conditions.1`). The page itself accepts some of these mistakes and
ignores the condition. Numbers are stored as text, as the page's inputs
store them. `get_saved_search` returns the tree and a link that opens it on
the page.

Any tenant role may save a search; only the person who saved it may update
or delete it, and `list_saved_searches` shows a key its user's own searches
plus those shared in the tenant. `shared: true` needs the `multi_tenant`
feature and is refused without it. A saved search does not keep a time
range, so `run_saved_search` needs one (`hours`, or `date_from` and
`date_to`) and returns the same rows, masked the same way, as the traffic
type's own search tool.

### Creating a mock or spy

`create_test` and `update_test` take the conditions a request must meet
as numbered rows, each with a `type`: for example `{"0": {"type":
"method", "operator": "equals", "value": "GET"}, "1": {"type": "path",
"operator": "equals", "pattern": "/health"}}`. A row without a known
type is refused, naming the row. A mock or spy saved without conditions
matches only a request that names it in its test-id header, whatever its
host, and the result of `create_test` carries a `warning` saying so. A
spy needs no `status_code`; `create_test` stores 200 when none is given,
as **New** in the editor does.

`create_test_from_exchange` builds the test the monitor's **Create Mock**
and **Create Spy** open in the editor, and checks each of its conditions
against the exchange as the editor's mismatch badge does. Its result says
`matches_source_exchange`; when that is false it names the conditions the
exchange does not meet in `mismatched_conditions`, with a `warning`. The
usual one is the test-id header: a request that sent none gets a new id,
so the test matches only a request that sends that header, until
`update_test` gives it conditions without it.

A mock without a response script comes back from `get_test` and
`create_test_from_exchange` with `response_script_starter`: what the mock
editor's **Convert to script** writes, the stored answer as a Lua script
that sends it as it is. To make the answer depend on the request, an
assistant saves it as `response_script` with `update_test` and changes it
from there. A body that is masked for you is left out of the script,
which then sends the stored body.

`get_test_guide` returns a short guide to writing one, with examples:
the condition rows, a mock's answer and its response script, and a spy's
assertions.

### Working with many mocks and spies at once

`list_tests` answers short rows in the order the proxy tries the tests
(priority, then the oldest first): name, host, each condition on one
line, status and when it was last saved, with `total` and `truncated`
when there are more than `limit`. `detail: true` answers each test whole.

Three tools read every mock and spy in one call, showing values the
tenant masks masked, as `get_test` does:

- `grep_tests` searches the text of every test for a pattern, as the
  editor's **Text** layout shows it, and names the test, the line and the
  field of each hit.
- `find_test_references` lists the tests that name a host (or take it
  through their host pattern), whose path conditions match a path, or
  that name a header, a query parameter, a `{{VARIABLE}}`, an
  environment or a label. Without a name it lists every name of that
  kind with how many tests use it.
- `lint_tests` lists what looks wrong, each with a severity: a test that
  an earlier one always answers first (`shadowed`) or that matches the
  same requests as an earlier one (`duplicate`), a condition that matches
  nothing, a variable or environment that no longer exists, a test
  without conditions, and a test no request matched in `days` days. A
  finding with a `fix` can be applied by passing its `fix` to
  `save_test_changes` as `lint_fixes`. Disabling a shadowed test leaves
  the requests its conditions match answered as before; a request that
  names it in its test-id header is no longer answered by it.

To change several tests together, `get_test` with `as_text: true` gives
a test as text, and `check_test_changes` takes the new texts
(`changes: [{test, text}]`, `{text, create: true}` for a new test,
`{test, delete: true}` to delete one) and shows each test's changed
lines without saving. `rename_in_tests` previews renaming a host, a
header, a query parameter, a `{{VARIABLE}}` (the references only: the
variable itself is renamed with `update_variable`) or a label key in
every test, and `replace_in_tests` a pattern replaced in every test's
text. `replay_test_changes` runs any of these against the newest
recorded requests and lists the ones that would reach another test, or
the same mock with a different answer, by exchange id. It reads
recorded requests, so the in-app assistant has it only where the tenant
lets it read traffic, and a key that reads masked values cannot replay a
condition on a masked header.

`save_test_changes` saves the same arguments in one go: every test or
none. A test changed since it was read is refused, and so is the whole
set. Its result carries `undo`; pass that back as `undo` to restore the
tests as they were, unless one was saved again since.

### Building a pipeline from a program

The tools give an assistant what the [pipeline editor](pipelines.md)
gives a person, from the same code, so a pipeline that passes them
passes a save:

1. `get_pipeline_guide` returns the pipeline format as text, built from
   the code a save runs. What it returns depends on its arguments:

   | Arguments | Returns |
   |---|---|
   | no `topic` | The core (what a pipeline is and its sections) and an index of the other topics: conditions, the places a step reads and writes, step outputs, errors, limits and the rest |
   | `topic` | That topic |
   | `topic` a plugin's id | That plugin's settings; `script` adds a short guide to writing Lua for a Script step |
   | `all` | The whole text |
   | `query`, a few words of the change ("remove the Server header"), and no topic | The three recipes that fit best |
   | `topic` `recipe:<slug>` | One recipe to copy |
   | `topic` `recipes` | The first few recipes in full, with an index of the rest |
   | `topic` `migrate:<slug>` | One [migration guide](assistant.md#migration-guides) |
   | `topic` `migrate` | The list of migration guides |

   Recipes are whole pipelines for common changes, each with a test
   that passes. Three kinds are found the same way:

   - the shipped ones;
   - a pipeline plugin's own, named `<plugin id>/<slug>`;
   - a tenant's own [recipes](assistant.md#recipes), named
     `tenant/<slug>`, which come first where one fits as well as a
     shipped one. A tenant recipe saved under a shipped recipe's slug is
     the one `recipe:<slug>` and a query answer with.

   A query that names the platform a user migrates from ("migrate our
   gateway config") also names the migration guide for it.

   Three tools manage the tenant's recipes: `list_recipes` lists them
   with the shipped ones; `save_recipe` saves one from `pipeline_text`
   and `tests_text`, or with `pipeline_id` from a stored pipeline and
   its tests, and keeps it only when every test passes; `delete_recipe`
   deletes one.

   `describe_pipelines` returns the same facts as data:

   - with `plugin`, one plugin's entry: its settings, the sections it
     may sit in, whether a timeout stops it;
   - with `vocabulary`, the places a step may read and write in each
     section, the condition types and operators, the error types and
     the limits;
   - with neither, the whole catalogue.
2. `validate_pipeline` checks a pipeline as `create_pipeline` would save
   it, or with `pipeline_id` as `update_pipeline` would change that one,
   and saves nothing. Each error names its field, its section
   (`before`, `implementation`, `after` or `on_error`) and its node: the
   node's step id, or its place such as `after/2` when it has none.
3. `preview_pipeline` runs a pipeline, saved or not, against a recorded
   exchange, as the editor's preview does: whether it matches, the
   request and response before and after, the bodies and what each step
   did. Nothing is sent.
4. `create_pipeline` or `update_pipeline` saves it. Give
   `update_pipeline` the pipeline's `updated_at` as you last read it,
   copied exactly (with its microseconds), in `expected_updated_at`, and
   an update made since (someone in the editor, another assistant) is
   refused instead of overwritten: the error starts with `stale` and
   names the current `updated_at` and who saved it. Read the pipeline
   again and apply your change to that.
5. `match_test_pipelines` runs a request you describe through the
   tenant's saved pipelines, as the editor's Test tab does, and lists
   every pipeline that matched with what its steps did.

A pipeline can also be read and written as YAML text, the form the
editor's **Text** layout shows. `get_pipeline_text` returns it with its
`updated_at`; `check_pipeline_text` checks a text without saving; and
`save_pipeline_text` saves a whole text, over `pipeline_id` or as a new
pipeline, through the same checks as `create_pipeline` and
`update_pipeline`, including `expected_updated_at`. A text that does not
read, or that the save check refuses, is refused with the line of each
problem, and nothing is saved. A list the text leaves out is saved
empty; a field it leaves out keeps its value. A top-level key written
twice is refused, here and in the Text layout, because only one of the
two would be read, and so is a key a step does not have, such as a
setting written beside `configuration:` instead of under it, because a
save would drop it. `preview_pipeline` takes a text as `text`, to
preview a change before it is saved. Each of the three text tools takes
`pipeline`, the pipeline's name, in place of `pipeline_id`.

Two tools answer questions about all of your pipelines at once, as
`grep` and "find references" do in a code editor, instead of reading the
pipelines one by one. `grep_pipelines` searches every pipeline's text
(and with `in: tests`, its tests) for a regular expression; each hit
names the pipeline, the line, and the section and step it is in, and
`output: pipelines` gives each matching pipeline with its count and where
its hits are. `find_pipeline_references` finds where a name is used: the
pipelines that call a pipeline (with `transitive: true`, also those that
reach it through others), the steps of a plugin, who reads or writes a
store, context value, variable or parameter, the steps that use a secret,
and the tests that mock a step. Calls and store use inside a Script count
when the script names them with a literal. Without a `name` it lists
every name of the kind with its counts: every pipeline with its callers,
for example, which shows a private pipeline nothing calls.
`lint_pipelines` lists what looks wrong or unused across them: private
pipelines nothing calls, calls to a disabled pipeline, stores read but
never written, test mocks of a step that is gone, inputs no step reads,
enabled pipelines without tests, pipelines that never run because an
earlier one matches their hosts and does not continue, runs of steps
repeated in several pipelines (candidates for `extract_pipeline`), and,
from the last `days` of traffic (30 by default), pipelines nothing
matched and steps none of their recent executions ran. A finding that
can be fixed carries a `fix`: pass the ones you want as `lint_fixes` to
`check_pipeline_changes` to preview them, and to `save_pipeline_changes`
to apply them (an unused private pipeline deleted, an unread input
dropped, a stale mock deleted). `create_pipeline_tests_from_traffic`
saves a test from a recent recorded exchange for each pipeline without
tests, or for the pipelines you name. `list_pipelines` gives one short
row per pipeline (its plugins and step count, not the steps themselves)
and says how many there are in all; `detail: true` adds each section's
steps.

`compare_traffic_with_pipeline` runs requests an old system handled
through a new pipeline, as [Compare with a pipeline](flow-comparison.md)
does: the backends' answers come from the recording, so nothing is sent,
and nothing is saved. Give it an `exchange_id` and a `pipeline`. It answers
with that request call by call or, with `requests` (up to 100), with what
differs in the newest ones to the same host, each difference counted once
with up to five exchange ids. Values are masked as you see recorded
traffic, and cut at 300 characters (a text diff at 1,000). Over HTTP it is
`POST /pipelines/compare-traffic`.

`search_http_proxy_logs` answers short rows, 20 unless you give `limit`, and
`more: true` when others match too. `detail: true`, or a `request_id`, adds
headers, query parameters and the start of each body. `simulation` keeps what
[simulations](simulations.md) sent (`only`), leaves it out (`without`) or keeps
one run's (its id).

`start_simulation` sends real requests: `get_simulation` says how many, what
answers them, what would keep it from starting (`cannot_start`) and what would
fail (`warnings`).

The migration tools do what the [Migrations](migrations.md) page does.
`list_migrations` says who answers in each environment, what the last comparison
came to, what keeps the pipeline from being switched to (`switch_blocked`) and what
is `next`. `get_migration` adds the differences, failures first, 30 at most, with
the values cut at 200 characters. `create_migration` and `update_migration` take
sites by id, name or host and the pipeline by id or name; `update_migration` turns
Compare on or off with `compare: {"Live": true}`. `compare_migration` answers with
what is new and what is fixed. `decide_migration_differences` decides several at
once or none, and a failure only with `confirm_failure`. The assistant in the app
asks its user before it sends that. From a client with an API key nobody is asked:
the flag is the client's own word that a person meant the failure.
`switch_migration` takes the environment (its name, `live`, or the site's host) and
`new_pipeline`, `old_platform`, `done` or `not_done`. Over HTTP they are under
`/migrations`.

Three tools say where pipelines spend their time and reductions, step by
step, with no recorded value in their answers (no URL, header, body or
step output). `find_costly_exchanges` lists the pipeline executions with
the most reductions, or with `by: time` the most step time, over the last
`hours` (24 by default), optionally of one `pipeline`.
`explain_exchange_performance` takes one exchange id and gives each
pipeline that ran on it as a tree of its steps, each with its own time,
reductions and time spent waiting on outbound calls (and `outside_us`
with `outside`, when part of a step's work ran outside the VM, which its
reductions leave out); a called pipeline's
steps sit under its Call step, and the exchanges a Request step made
through the proxy are followed and shown with their own pipelines'
steps. Its `top_reductions` and `top_time` name the costliest steps by
their path, such as `quote › fetch → parts › map-parts`.
`get_pipeline_performance` ranks the tenant's pipelines over a window by
total reductions (or `sort: time`, `p95`, `failed`, `matched`) from the
pipeline metrics, or from the executions written when metrics are off,
and with `pipeline` also ranks that pipeline's steps from its newest
executions, its callees' steps and those of the exchanges its Request
steps made through the proxy included.

A change that spans pipelines is checked and saved as one.
`check_pipeline_changes` takes several pipelines' new texts
(`[{pipeline, text}]`) and checks them together: each one's changed lines
and what it would remove, and the tests of every changed pipeline and of
every pipeline that calls one, run with all the changes in place.
`rename_in_pipelines` previews a rename everywhere it is used: a store in
every pipeline and script that uses it, a variable or a step in one
pipeline (a step's test mocks with it), a key of a step's output
(`kind: step_output`, with `step`), an input, inner or context name a
pipeline declares, with the callers and nested pipelines that pass or
read it, or a pipeline's own name (`kind: pipeline`), with the Call steps
and scripts that call it by name. `replace_in_pipelines` previews a regular expression replaced
in every pipeline's text, such as a moved host. Neither saves anything;
`save_pipeline_changes` saves `changes`, or the same arguments as
`rename` or `replace`, in one go: every pipeline or none, refused while
a test fails unless you pass `allow_failing_tests`.

A change set can also create a pipeline (`create: true`) or delete one
(`delete: true`, refused while another pipeline still calls it).
`extract_pipeline` previews moving a run of a pipeline's steps into a
new private pipeline that a Call step runs in their place, the variables
they read passed as its inputs; `inline_pipeline` previews the reverse,
a Call step replaced by the called pipeline's steps. Pass `replay: 5` to
`check_pipeline_changes` to also run each changed pipeline, as it is and
as changed, on the last five recorded exchanges it ran on: it lists the
exchanges it would answer differently and what differs (status, header
names, bodies, step outcomes), without showing recorded values. Every
save answers an `undo`; pass it back to `save_pipeline_changes` (or to
`check_pipeline_changes` first) to restore the pipelines as they were,
unless one of them, or a test mock the save moved, was changed again
since.

The text tools carry the pipeline's tests as well. `get_pipeline_text`
returns them as `tests`, a YAML list with each test's name, request and
expectations. `check_pipeline_text` runs the pipeline's stored tests on
the text you check, and with `tests` the tests you write too, without
saving anything, and answers `tests_passed` with each test's outcome and
failing expectations. On a stored pipeline it also runs the tests of
every pipeline that calls it, directly or through others, with the text
in place of the stored one, and answers `caller_tests_passed` with each
of those tests' outcome: a change that breaks a caller shows here, not
after the save. And it lists under `removes` what saving the text would
delete, such as the steps of a section the text leaves out. Write a test of the change you want first, then
change the text until it passes:

```yaml
- name: sends X-Env
  request: {method: GET, url: http://api.example/orders/1}
  answers: [{kind: upstream, status_code: 200, response_body: '{"id":1}'}]
  expectations:
    assertions:
      - {type: request_header, header_name: X-Env, operator: equals, value: staging}
```

`request` is what the client sends, `answers` what the upstream
returns (200 with `{}` when left out), and `expectations` what must then
be true. `save_pipeline_text` with the same `tests` runs them again,
saves nothing unless every test, stored ones included, passes, and then
saves the tests with the pipeline. A test named like a stored one
changes only the fields it gives, so write its name and the
expectations that change. An operator its assertion type does not take
is refused on its line, naming the ones it does.

Most pipelines start from a recorded exchange. `get_pipeline_text` with
`exchange_id` (and no `pipeline_id`) returns a new pipeline that matches
requests like it, a test of it in `tests`, and the exchange's request
and recorded answers as `exchange`. The test names the exchange instead
of copying it:

```yaml
- name: GET /orders/1
  exchange: 0f0e4c1a-3b7d-4c55-9a51-2f6c3e1d8b90
  expectations:
    assertions:
      - {type: response_body, operator: not_contains, value: internal_id}
```

`exchange:` gives the test the request the client sent and the answers
the upstream and every call gave, so the test checks the change against
what the upstream really answers. With `pipeline_id` as well, the text
is that pipeline's instead. A test cannot run on a pipeline that does
not get the request: when a pipeline of yours forwards it first, the
result names that pipeline.

When the exchange has a JSON or XML body, the result also carries
`script_starters`: for the request body, the response body or both, the
Lua script the Script step editor's **Generate from step input** writes,
which rebuilds the body as it is, with the mode it runs in: Stream for
a body with a list of objects (each element changed as it arrives, the
body never held whole), Full body for any other. It holds the body's key
names, never its values, so an assistant changing a body starts from
the body's real shape.

A value masked for you reads as `masked:` and eight characters, the
same for the same value wherever it appears, here and in the
[Tests panel](pipeline-tests.md#masked-values-in-a-run). Written in an
expectation, it stands for that value, so a test can say that the
Authorization header reaches the upstream unchanged without anyone
reading it. A test accepts only the values its exchange or the
pipeline's stored tests hold, and not in a regex.

The tenant's [conventions](assistant.md#conventions) apply to every
save here. A refusing rule refuses the save with its message on the
line it is about, as any other save check:

```text
The pipeline does not pass the save check; nothing was saved.
line 1: name: Pipeline names are team-service (for example shop-orders)
```

A warning rule saves and lists the message among the result's
`warnings`. `get_pipeline_text`'s `note` ends with one line for each
rule on what you are about to write ("Step ids here: …, for example
add-env."), and its `tests` start with a comment line for the test-name
rule, so a first try can keep them. With **New pipelines need tests**
set (every tenant starts with it, refusing), `save_pipeline_text`
without `tests`, `create_pipeline` and
`create_pipeline_from_exchange` refuse a new pipeline (a private one
excepted) with "Nothing was
saved:", the rule's message and the way on: send the text again to
`save_pipeline_text` with the tests that passed in
`check_pipeline_text`. Changing a stored pipeline is not affected.

`get_pipeline` also lists the pipeline's callers: the pipelines that
call it, which keep it from being deleted. The pipeline format is
`get_pipeline_guide`'s result rather than part of the `create_pipeline`
description, because a client sends every tool's description with every
request to its model, and most requests never need the guide. It comes in
topics for the same reason: a change to one step needs the core and that
step's plugin, a small part of the whole. `get_pipeline_text`'s `note`
names the recipes that do what the pipeline's steps do (a pipeline that
removes a response header gets the response-header recipe), or, read
from an exchange, those that fit its answer.

A tenant administrator may replace a tool's description, and the pipeline
guide's core and topics, for their tenant on the Assistant group's
[Context](assistant.md#context-and-notes) page. The list a client
gets from `tools/list` in that tenant carries those descriptions, and
`get_pipeline_guide` those texts, for every client alike, so the agents
other members connect with their own keys read the edited texts too (a
super admin's own key reads the shipped ones); the
same holds for the tenant's notes on a plugin, which `get_pipeline_guide`
adds after the plugin's topic. A
tool's input schema and what it does are never changed: a description
can steer what an agent tries, never what the tool allows it.

The same page can turn a tool off for the tenant: it leaves the
`tools/list` answer and a call to it is refused, for every client, as a
tool outside your role is. A guide topic or a recipe turned off there is
no longer served by `get_pipeline_guide` either, and neither is a
migration guide.

### Changing a pipeline for a request

A [request](requests.md) can hold its own draft of a pipeline, a **request
draft** (see [Pipeline drafts](work.md#pipeline-drafts)). It is not the same as
the unsaved edits in an [open editor](#working-in-an-open-editor). With a
`request`, the pipeline tools work on the request draft and leave the
pipeline as it is:

- `create_pipeline_draft` creates the draft of one pipeline, and links the pipeline
  to the request when it is not linked. Without `pipeline_id` it creates one
  of every pipeline the request names. It is refused until a person has
  reviewed the [plan](work.md#plan), when the assistant calls it;
  `without_plan: true` is for a person who said to go on without one, and
  the assistant asks them each time. `plan_request` with `pipelines` links every
  pipeline the plan changes before that.
- `get_pipeline_text` reads it, with how many versions it is behind and any
  errors. `check_pipeline_text` and `preview_pipeline` try a change.
- `save_pipeline_text` saves its text, tests for it, or both, and
  starts the draft when there is none. Pass `expected_updated_at` from the
  read: a draft that someone else saved in between is not overwritten. The
  tests belong to the request, as those written in the draft's editor do. The
  answer has the results of the run and what is left to do. The assistant
  saves the tests first: a text is refused until a person has
  [agreed on them](work.md#agree-that-the-tests-are-right).
  `without_agreed_tests: true` is for a person who said to go on before that, and
  the assistant asks them each time. Your own client is not held to the order.
- `list_pipeline_tests` with `pipeline_id` and `request` lists its tests, and
  `run_pipeline_tests` runs them on the draft.
- `discard_pipeline_draft` removes the draft and the request's tests of it.

They need `developer` or above and a request that is neither built nor
declined. A value that is masked for you is shown as its mask, and a
text that would save a mask in its place is refused. No tool puts a draft into its pipeline or says that a
test is right: both are done on the request's page.

An assistant conversation that works on a request changes the request draft by
default. A call that would change the pipeline itself is refused, and the error names
the call to make instead. `pipeline_itself: true` is for a person who asked for
the pipeline itself. A client with an API key of its own names the request with
`request`, or changes the pipeline as before.

### Working in an open editor

A pipeline or test open in its editor has one set of unsaved edits. An
assistant can join them and work alongside the people there, who
see its changes as they happen, under the name of its API key:

1. `list_editing_sessions` lists what people have open, including a
   new pipeline or test not saved yet.
2. `join_editing_session` with the document's id (`kind: "test"` for a
   test; no id for a new one; `watch: true` to only read) returns a
   token and the edits: the document as it stands, its revision, what it
   changes compared with the saved one and who changed it, the recent
   activity and who is there. Joining an editor the assistant is already in
   gives back its place and token, so it shows once however often it
   joins; another assistant conversation shows on its own. Editing a pipeline or a
   test needs `developer` or above; watching any role. An open test holds
   the values the test recorded, so a key that reads the tenant's data
   masked (the assistant below the **Traffic, unmasked** data access included)
   does not join one while the tenant masks anything: it reads and
   changes the test with `get_test` and `update_test`. `focus_editing_session`
   tells the others what the assistant is about to work on.
3. `apply_editing_ops` applies a list of changes, each on its own:
   applied, gone (removed in the meantime) or refused with a reason. It
   also returns what the others did since the revision you name.
   For a pipeline, `join_editing_session` with `text: true` returns the
   edits as YAML text instead (the text of the editor's Text layout),
   and `apply_editing_text` takes the whole text back: it is checked as
   a save would check it, and nothing changes when it fails; otherwise
   what differs lands as the assistant's changes, which the people
   there see as usual. One call does the whole change. When it
   changed a saved pipeline's edits, the answer carries `tests`: the
   pipeline's enabled tests run against the edits as they now stand, from
   their own mocks, sending and storing nothing (how many passed, and
   each failing test with what failed). Past 50 enabled tests they are
   skipped with a reason. `get_editing_changes` with `tests: true` runs them on demand:
   after `apply_editing_ops`, or after someone else changed something.
4. `get_editing_changes` returns what changed since a revision; call it
   before each decision. A call every five minutes keeps the assistant in
   the editor; after that it leaves.
5. `preview_editing_draft` runs the edits as they stand against a
   recorded exchange (the pipeline's linked one unless you name
   another), as `preview_pipeline` does for a saved pipeline, so you see
   what your changes do before saving. `preview_editing_draft_outcomes`
   answers only whether it matched and what each step did, with no value
   from the exchange.
6. `commit_editing_session` saves the edits as the pipeline's new version, under the
   API key's user; `leave_editing_session` leaves.

Nothing is locked: when the assistant and a person change the same
field, the later change wins. The changes an assistant can make, and
the whole loop, are in the `join_editing_session` description. Without
the `collaborative_editing` gate one person edits a document at a time,
but an assistant joins as well: the limit counts people.

While people have it open, `update_pipeline` (or `update_test`) is
refused with an error starting `editing_session_open` that names them:
join them instead, or pass `force: true` to write over their edits (the
people in the editor are told it was saved elsewhere). An editor the API
key's own user is alone in, with no unsaved edits, does not refuse:
their editor takes the saved version.

### Working through the test review with the people in it

The [**Tests**](app:/tests) page can review stale mocks and failing tests.
An assistant can take part in the same review, under the name of its API
key:

1. `list_review_items` lists the update candidates (a newer exchange
   suggests a mock is out of date) and the failing tests, by test ids or a
   `key=value` label, with who is on each item. `list_tests` marks the same
   tests with `update_available` and `last_execution_result`.
2. `join_review_session` returns a token. `focus_review_item` says which
   item the assistant is on, so the people's Next skips it.
3. `get_review_item` reads an item: the candidate's diffs, or the failed
   execution's assertions. These are recorded values, masked as the page
   masks them unless the key may read them unmasked.
4. `propose_review_verdict` leaves a suggestion that a person takes in
   their review with one click. `apply_review_verdict` carries a verdict
   out at once: accept the body, headers, status or everything into the
   mock, dismiss, add an ignore rule to the test, or accept the observed
   values of failed assertions. A candidate someone else decided first
   (`already_settled`) and a test that changed after it was read (`stale`)
   are refused; read the item again.
5. `get_review_changes` returns what happened since a `seq`;
   `leave_review_session` leaves.

A dismissal hides the change, not only that exchange: a later exchange
carrying the same change is not offered again (see
[Test staleness](staleness.md)). `list_dismissed_changes` lists what a
mock's dismissals hide, with no recorded values, and
`restore_dismissed_change` takes one back so the candidate is pending
again; it needs `developer` or `tenant_admin`. Neither needs a session.
Without the `collaborative_editing` gate one person is in the shared
review and anyone else reviews on their own, unseen; an assistant always
joins.
