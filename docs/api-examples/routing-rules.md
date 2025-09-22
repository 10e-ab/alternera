# Routing Rules API Examples

## Authentication
All API requests require authentication using a Bearer token in the Authorization header.

### Authentication Format
```
Authorization: Bearer apikey_[your-api-key-here]
```

### How to Get an API Key
1. Go to the Tenant Admin page or User Settings page
2. Click "Generate API Key"
3. Save the complete API key that starts with `apikey_`
4. The API key will only be shown once - save it securely

### Important Notes
- The API uses Bearer token authentication (NOT Client-Id/Client-Secret headers)
- The Client ID shown in the table is for reference only
- You must use the complete API key including the `apikey_` prefix
- Client-Id/Client-Secret headers are used for proxy authentication, not for the REST API

## Base URL
```
http://localhost:4000/api
```

## 1. List All Routing Rules

```bash
curl -X GET "http://localhost:4000/api/tenants/{tenant_id}/routing-rules" \
  -H "Accept: application/vnd.api+json" \
  -H "Content-Type: application/vnd.api+json" \
  -H "Authorization: Bearer apikey_[your-api-key-here]"
```

## 2. Create a Routing Rule

### Example: Create a rule similar to dassault-sapi

```bash
curl -X POST "http://localhost:4000/api/tenants/{tenant_id}/routing-rules" \
  -H "Accept: application/vnd.api+json" \
  -H "Content-Type: application/vnd.api+json" \
  -H "Authorization: Bearer apikey_[your-api-key-here]" \
  -d '{
    "data": {
      "type": "routing_rule",
      "attributes": {
        "name": "new-api-rule",
        "description": "Route new API to backend service",
        "host_pattern": "localhost:8100",
        "priority": 100,
        "enabled": true,
        "continue": false,
        "conditions": [
          {
            "type": "path",
            "pattern": "/new-api/v1",
            "operator": "starts_with"
          }
        ],
        "request_transformations": [
          {
            "type": "rewrite_host",
            "target_host": "localhost:8112"
          }
        ],
        "response_transformations": []
      }
    }
  }'
```

### Example: Create a rule with multiple conditions

```bash
curl -X POST "http://localhost:4000/api/tenants/{tenant_id}/routing-rules" \
  -H "Accept: application/vnd.api+json" \
  -H "Content-Type: application/vnd.api+json" \
  -H "Authorization: Bearer apikey_[your-api-key-here]" \
  -d '{
    "data": {
      "type": "routing_rule",
      "attributes": {
        "name": "secure-api-rule",
        "description": "Route secure API with method and protocol conditions",
        "host_pattern": "api.example.com",
        "priority": 50,
        "enabled": true,
        "conditions": [
          {
            "type": "path",
            "pattern": "/secure-api/v1",
            "operator": "starts_with"
          },
          {
            "type": "method",
            "value": "POST"
          },
          {
            "type": "protocol",
            "value": "https"
          }
        ],
        "request_transformations": [
          {
            "type": "rewrite_host",
            "target_host": "backend.internal:9000"
          },
          {
            "type": "headers",
            "add": {"X-Forwarded-Proto": "https"},
            "remove": ["X-Debug"],
            "modify": {}
          }
        ]
      }
    }
  }'
```

## 3. Update a Routing Rule

```bash
curl -X PATCH "http://localhost:4000/api/tenants/{tenant_id}/routing-rules/{rule_id}" \
  -H "Accept: application/vnd.api+json" \
  -H "Content-Type: application/vnd.api+json" \
  -H "Authorization: Bearer apikey_[your-api-key-here]" \
  -d '{
    "data": {
      "type": "routing_rule",
      "attributes": {
        "enabled": false,
        "priority": 200
      }
    }
  }'
```

## 4. Delete a Routing Rule

```bash
curl -X DELETE "http://localhost:4000/api/tenants/{tenant_id}/routing-rules/{rule_id}" \
  -H "Accept: application/vnd.api+json" \
  -H "Content-Type: application/vnd.api+json" \
  -H "Authorization: Bearer apikey_[your-api-key-here]"
```

## 5. Get a Single Rule

```bash
curl -X GET "http://localhost:4000/api/tenants/{tenant_id}/routing-rules/{rule_id}" \
  -H "Accept: application/vnd.api+json" \
  -H "Content-Type: application/vnd.api+json" \
  -H "Authorization: Bearer apikey_[your-api-key-here]"
```

## Condition Types

- **path**: Match URL path patterns
  - Operators: `equals`, `starts_with`, `contains`, `regex`
- **method**: Match HTTP methods
  - Values: `GET`, `POST`, `PUT`, `PATCH`, `DELETE`, etc.
- **protocol**: Match protocol
  - Values: `http`, `https`
- **headers**: Match request headers
- **query**: Match query parameters
- **port**: Match port numbers

## Transformation Types

### Request Transformations
- **rewrite_host**: Change the target host
- **rewrite**: Change the URL path
- **headers**: Add, modify, or remove headers
- **protocol**: Change protocol (http/https)

### Response Transformations
- **headers**: Add, modify, or remove response headers

## Notes

1. Rules are evaluated in priority order (lower numbers first)
2. Set `continue: true` to allow subsequent rules to also be evaluated
3. The `host_pattern` determines which incoming requests the rule applies to
4. All API responses follow JSON:API specification format