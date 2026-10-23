# Pipelines API Examples

A pipeline matches requests by host pattern and conditions and runs them
through an ordered list of plugin steps. Over the JSON:API it is the
`pipeline` type, under `/api/json/tenants/{tenant_id}/pipelines`.

## Authentication

Every request carries an API key as a Bearer token:

```
Authorization: Bearer apikey_[your-api-key-here]
```

Keys are generated on **Settings → API & Integration** and shown once. The
Client-Id/Client-Secret headers authenticate proxy users, not the API.

## Base URL

```
http://localhost:4000/api/json
```

## 1. List the pipelines

Sorted by priority, then name; paginated with `page[offset]` and
`page[limit]` (100 by default, 1000 at most).

```bash
curl "http://localhost:4000/api/json/tenants/{tenant_id}/pipelines" \
  -H "Accept: application/vnd.api+json" \
  -H "Authorization: Bearer apikey_[your-api-key-here]"
```

## 2. Create a pipeline

### Rewrite the host of one path

```bash
curl -X POST "http://localhost:4000/api/json/tenants/{tenant_id}/pipelines" \
  -H "Accept: application/vnd.api+json" \
  -H "Content-Type: application/vnd.api+json" \
  -H "Authorization: Bearer apikey_[your-api-key-here]" \
  -d '{
    "data": {
      "type": "pipeline",
      "attributes": {
        "name": "new-api",
        "description": "Send the new API to its backend",
        "host_pattern": "localhost:8100",
        "priority": 100,
        "enabled": true,
        "continue": false,
        "conditions": [
          {"type": "path", "operator": "starts_with", "pattern": "/new-api/v1"}
        ],
        "steps": [
          {
            "plugin": "rewrite",
            "settings": {
              "direction": "request",
              "rewrites": [
                {"type": "rewrite_host", "target_host": "localhost:8112"}
              ]
            }
          }
        ]
      }
    }
  }'
```

### Several conditions and steps

```bash
curl -X POST "http://localhost:4000/api/json/tenants/{tenant_id}/pipelines" \
  -H "Accept: application/vnd.api+json" \
  -H "Content-Type: application/vnd.api+json" \
  -H "Authorization: Bearer apikey_[your-api-key-here]" \
  -d '{
    "data": {
      "type": "pipeline",
      "attributes": {
        "name": "secure-api",
        "host_pattern": "api.example.com",
        "priority": 50,
        "conditions": [
          {"type": "path", "operator": "starts_with", "pattern": "/secure-api/v1"},
          {"type": "method", "value": "POST"},
          {"type": "protocol", "value": "https"}
        ],
        "labels": {"team": "payments"},
        "steps": [
          {
            "plugin": "rewrite",
            "settings": {
              "direction": "request",
              "rewrites": [
                {"type": "rewrite_host", "target_host": "backend.internal:9000"},
                {
                  "type": "headers",
                  "add": {"X-Forwarded-Proto": "https"},
                  "remove": ["X-Debug"],
                  "modify": {}
                }
              ]
            }
          },
          {
            "plugin": "rewrite",
            "settings": {
              "direction": "response",
              "rewrites": [
                {"type": "headers", "add": {"X-Served-By": "backend"}}
              ]
            }
          },
          {
            "plugin": "transform",
            "settings": {
              "direction": "response",
              "actions": [
                {"action": "json_remove", "field": "internal_id"}
              ]
            }
          },
          {
            "plugin": "configuration",
            "settings": {"retry_policy": "safe", "timeout_ms": 30000}
          }
        ]
      }
    }
  }'
```

Each plugin checks its settings on save. An unknown plugin id, or settings
the plugin refuses, answers `400` with an error that names the step's
position. The `configuration` plugin is gated on the `configuration_plugin`
licence feature.

### From a recorded exchange

Seeds the host pattern, a method and a path condition from the exchange,
with no steps; add them with an update.

```bash
curl -X POST "http://localhost:4000/api/json/tenants/{tenant_id}/pipelines/from-exchange" \
  -H "Accept: application/vnd.api+json" \
  -H "Content-Type: application/vnd.api+json" \
  -H "Authorization: Bearer apikey_[your-api-key-here]" \
  -d '{
    "data": {
      "type": "pipeline",
      "attributes": {"exchange_id": "{exchange_id}", "name": "from-exchange"}
    }
  }'
```

## 3. Update a pipeline

`steps`, `conditions` and `labels` are replaced whole.

```bash
curl -X PATCH "http://localhost:4000/api/json/tenants/{tenant_id}/pipelines/{pipeline_id}" \
  -H "Accept: application/vnd.api+json" \
  -H "Content-Type: application/vnd.api+json" \
  -H "Authorization: Bearer apikey_[your-api-key-here]" \
  -d '{
    "data": {
      "type": "pipeline",
      "id": "{pipeline_id}",
      "attributes": {"enabled": false, "priority": 200}
    }
  }'
```

## 4. Delete a pipeline

```bash
curl -X DELETE "http://localhost:4000/api/json/tenants/{tenant_id}/pipelines/{pipeline_id}" \
  -H "Accept: application/vnd.api+json" \
  -H "Authorization: Bearer apikey_[your-api-key-here]"
```

## 5. Get one pipeline

```bash
curl "http://localhost:4000/api/json/tenants/{tenant_id}/pipelines/{pipeline_id}" \
  -H "Accept: application/vnd.api+json" \
  -H "Authorization: Bearer apikey_[your-api-key-here]"
```

Earlier versions of a pipeline are the `pipeline-version` type, under
`/api/json/tenants/{tenant_id}/pipeline-versions`.

## Condition types

- **path**: `operator` `equals` (the default), `starts_with`, `contains`,
  `regex` or `matches` (a wildcard or `^` regex), against `pattern` (or
  `value`)
- **method**: `value`, one method or a list
- **protocol**: `value`, `http` or `https`
- **headers**, **query**: a name and an optional value
- **port**: `value`

Any condition takes `"negate": true`. The user guide's Pipelines page,
section Conditions, lists every type and operator.

## Plugins

| Plugin id       | Settings |
|-----------------|----------|
| `rewrite`       | `direction` (`request` or `response`, required) and `rewrites`: on the request a list of `protocol`, `rewrite_host`, `rewrite_url` (a `target_url`), `headers`, `path`, `rewrite` and `query` rewrites (each naming its `type`), on the response `headers` only |
| `transform`     | `direction` (`request` or `response`, required) and `actions`: a list of body actions (`replace`, `append`, `prepend`, `regex_replace`, `json_set`, `json_remove`, `json_rename`, `json_merge`) with the fields each reads and no `type` |
| `configuration` | `retry_policy`, `timeout_ms`, `protocol_preference` |

## Notes

- Pipelines are evaluated in priority order, lower numbers first.
- `continue: true` lets the remaining pipelines be matched against the
  transformed request.
- `host_pattern` decides which requests a pipeline is considered for.
- Responses follow the JSON:API specification.
