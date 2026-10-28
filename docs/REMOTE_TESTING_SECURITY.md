# Remote Testing Security Guide

## Overview

The remote testing infrastructure adds HTTP API endpoints for test configuration and data access. These endpoints are protected by multiple security layers but must be handled carefully to avoid security risks.

## Security Architecture

### 1. Test Mode Flag

**Location:** `config/config.exs`, `config/dev.exs`, `config/test.exs`, `config/prod.exs`

```elixir
# config/config.exs (default)
config :alternera_proxy, :test_mode_enabled, false

# config/dev.exs
config :alternera_proxy, :test_mode_enabled, true

# config/test.exs
config :alternera_proxy, :test_mode_enabled, true
```

**CRITICAL: Production Settings**

```elixir
# config/runtime.exs or config/prod.exs
# MUST be false in production
config :alternera_proxy, :test_mode_enabled, false
```

If `test_mode_enabled` is false, all test API endpoints return 403 Forbidden.

### 2. API Key Authentication

All test API endpoints require API key authentication via Bearer token:

```bash
curl -H "Authorization: Bearer <api-key>" \
  http://localhost:4000/api/test/metrics/enable
```

**API Key Verification:**
- Uses existing API key infrastructure (same as production APIs)
- Validates key hash against database
- Checks expiration dates
- Only active keys are accepted

### 3. Tenant and Role

Authentication alone is not enough: the controllers behind `/api/test` and
`/api/system` run with authorization bypassed, so
`AlterneraProxyWeb.OperationalApiAccess` decides what a key may do. For every
endpoint that names a tenant (the `:id` path segment or a `tenant_id`
parameter):

- **Reach.** A key bound to a tenant reaches that tenant only. A tenant-less
  super-admin key reaches every tenant while the super-admin bypass is
  licensed.
- **Role.** The key's effective role is the lower of its own role and its
  user's *current* enabled membership role in that tenant, so a key stops
  working when its user is demoted, disabled or removed. Changing tenant
  settings, compiling pipelines and pausing rate limiting need `tenant_admin`;
  minting test identities and reading the tenant CA need `test_admin`; reads
  need any role.
- **Test-mode allowance.** While `test_mode_enabled` is true, a tenant-bound
  key may also reach another tenant where its user holds the required role
  through an enabled membership; the super-admin bypass does not count here.
  The system-test runner key relies on this for the tenants the tests create
  themselves. With test mode off there is no such exception.

One `/api/system` read reaches beyond a single tenant and is restricted
further: `pool-stats` lists only the key's own tenant's pools unless the key
is tenant-less and its user holds the licensed super-admin bypass.
`reset-rate-limits` resets only the named tenant's own counters — the per-IP
failed-authentication blocks are not tenant state and are left alone.

An endpoint whose effect is installation-wide is judged installation-wide
even when it names no tenant: `refresh-settings`, `force-refresh-ip-cache`,
`clear-rate-limit`, `metrics/enable` and `metrics/disable` need
`tenant_admin` in the key's own tenant, or the licensed bypass for a
tenant-less key. `force-refresh-ip-cache` accepts a `tenant_id` only to
reseed one address; the reset itself clears every tenant's cached IP entries
and the failed-authentication counters with them. `clear-rate-limit` lifts
one address's block — `AuthRateLimiter` is keyed on the client address, so
that block is not tenant state, which is also why `reset-rate-limits` leaves
the table alone entirely. The two metrics routes are one switch behind every
tenant's collection: turning it off detaches the telemetry handlers for the
whole installation and survives the call, turning it back on discards the
running window, and no UI does either.

`GET /api/test/metrics/report` is deliberately not in that list. It needs
only a valid key, and it answers with every tenant's traffic folded into one
aggregate — request volume, status distribution, latency percentiles,
handshake and refusal counts. There are no per-tenant figures in it, but an
installation that hands keys to people who should not see its total volume
should know that this route shows it.

The other side of the same rule: an effect reaches only as far as the caller
was judged. `invalidate-all-caches` reloads the tenant it names, and
`refresh-settings`, which names none, reloads the tenant its key is bound to
— so one tenant's key cannot set off a read of every tenant's settings. A
tenant-less key under the licensed bypass still covers the installation.

### 4. Audit Logging

All test API access is logged with:
- Endpoint accessed (method + path)
- Remote IP address (including X-Forwarded-For)
- User agent
- Timestamp

**Example log entry:**
```
[info] Test API access: POST /api/test/tenants/123/configure remote_ip=192.168.1.100 user_agent=curl/7.79.1
```

Review logs regularly:
```bash
grep "Test API access" logs/info.log
```

## API Endpoints and Risks

### Tenant Configuration Endpoints

**Risk Level: HIGH**

These endpoints can modify tenant settings:

- `POST /api/test/tenants/:id/configure` - Change protocol settings
- `POST /api/test/tenants/:id/reset` - Reset to defaults
- `POST /api/test/tenants/:id/passthrough` - Configure ignored hosts
- `POST /api/test/tenants/:id/passthrough/clear` - Clear ignored hosts

**Potential Impact:**
- Unauthorized tenant configuration changes
- Disabling security features (if enabled in production)
- Modifying routing or recording behavior

**Mitigation:**
- Only enabled in dev/test environments
- Requires a key with an effective `tenant_admin` role in that tenant
- All access is logged

### Performance Metrics Endpoints

**Risk Level: MEDIUM**

- `POST /api/test/metrics/enable` - Enable metrics collection
- `POST /api/test/metrics/disable` - Disable metrics collection
- `GET /api/test/metrics/report` - Get metrics data

**Potential Impact:**
- Performance overhead from metrics collection
- Information disclosure (performance characteristics)

**Mitigation:**
- Metrics are ephemeral (in-memory only)
- Only enabled in dev/test environments
- Requires valid API key

### Exchange Query Endpoints

**Risk Level: MEDIUM**

- `GET /api/test/exchanges` - List exchanges with filters
- `GET /api/test/exchanges/:id` - Get specific exchange

**Potential Impact:**
- Information disclosure (request/response data)
- Privacy concerns if real data is proxied
- Could leak sensitive headers, credentials, etc.

**Mitigation:**
- Scoped to one tenant: the key's own, or `?tenant_id=` for a tenant its user holds a role in
- Results limited to 1000 records per query
- Only enabled in dev/test environments
- Requires valid API key

## Best Practices

### 1. Never Enable Test Mode in Production

**Verification Checklist:**

```bash
# Check production config
grep -r "test_mode_enabled" config/

# Expected result in config/runtime.exs or config/prod.exs:
# config :alternera_proxy, :test_mode_enabled, false
```

### 2. Rotate API Keys Regularly

For test/staging environments:
```bash
# Create new API key in Phoenix UI
# Update environment variable
export TEST_API_KEY=new-key-here

# Deactivate old key in UI
```

### 3. Restrict API Key Permissions

Create dedicated API keys for testing:
- Short expiration (e.g., 30 days)
- Clear naming (e.g., "CI/CD Test Key")
- Deactivate when not in use

### 4. Monitor Access Logs

Regularly review test API usage:
```bash
# Check recent test API calls
grep "Test API access" logs/info.log | tail -50

# Check for unauthorized access attempts
grep "Test API authentication failed" logs/error.log
```

### 5. Use Firewall Rules

For staging/test environments, restrict access to test APIs:
```nginx
# Example nginx rule
location /api/test/ {
    # Only allow specific IPs
    allow 192.168.1.0/24;  # Office network
    allow 10.0.0.0/8;      # VPN network
    deny all;

    proxy_pass http://localhost:4000;
}
```

### 6. Environment Isolation

Use separate API keys per environment:
```bash
# CI/CD
export TEST_API_KEY=$CI_TEST_API_KEY

# Local development
export TEST_API_KEY=$DEV_TEST_API_KEY

# Staging
export TEST_API_KEY=$STAGING_TEST_API_KEY
```

## Security Incidents

### If Test Mode Accidentally Enabled in Production

**Immediate Actions:**
1. Disable test mode in config
2. Deploy configuration change immediately
3. Rotate all API keys
4. Review access logs for unauthorized usage
5. Audit any tenant configuration changes

```bash
# Emergency fix
# Update config/runtime.exs
config :alternera_proxy, :test_mode_enabled, false

# Deploy
mix release
./deploy.sh

# Review logs
grep "Test API access" logs/info.log > /tmp/test_api_audit.log
```

### If Unauthorized API Access Detected

**Actions:**
1. Deactivate compromised API key immediately
2. Review all actions performed with that key
3. Check for tenant configuration changes
4. Verify no sensitive data was accessed
5. Create incident report

## Code Review Checklist

When reviewing code changes related to test infrastructure:

- [ ] Test mode is NOT enabled in production config
- [ ] New test endpoints have `verify_test_mode_enabled` plug
- [ ] New endpoints that name a tenant go through the controller's `authorize_tenant` plug (`OperationalApiAccess`) with the role the resource policies would require
- [ ] Sensitive operations are logged
- [ ] API responses don't leak sensitive data
- [ ] Input validation is present
- [ ] Error messages don't reveal internal details

## Configuration Checklist

Before deploying to production:

- [ ] `config/runtime.exs`: `test_mode_enabled: false`
- [ ] `config/prod.exs`: Warning comment about test mode
- [ ] Test API routes are clearly marked in router
- [ ] Firewall rules restrict access to test endpoints (if applicable)
- [ ] API keys for test environments have short expiration
- [ ] Monitoring alerts configured for test API access logs

## Testing Security

Verify security measures are working:

```bash
# 1. Test mode disabled in production
curl -H "Authorization: Bearer $API_KEY" \
  http://production.example.com/api/test/metrics/enable

# Expected: 403 Forbidden
# {"error":"Test mode not enabled",...}

# 2. API key required
curl http://localhost:4000/api/test/metrics/enable

# Expected: 401 Unauthorized
# {"error":"Missing authentication",...}

# 3. Invalid API key rejected
curl -H "Authorization: Bearer invalid-key" \
  http://localhost:4000/api/test/metrics/enable

# Expected: 401 Unauthorized
# {"error":"Invalid API key",...}

# 4. Audit logging works
# Check logs after making test API call
grep "Test API access" logs/info.log
```

## Additional Resources

- [API Authentication Guide](API_AUTHENTICATION.md) *(if exists)*
- [Security Review Framework](SECURITY_REVIEW.md)
