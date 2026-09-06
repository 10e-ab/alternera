# Storage Configuration

ReactiveProxy allows you to configure where certificates, large request/response bodies and MCP exports are stored. By default, these are stored under the `priv` directory, but you can customize the locations for production deployments.

## Configuration Options

Storage paths can be configured in two ways:

### 1. Application Configuration

In your `config/config.exs` or `config/runtime.exs`:

```elixir
config :reactive_proxy,
  storage_paths: [
    # Directory for generated leaf certificates
    ssl_certs_dir: "/var/lib/reactive_proxy/ssl/certs",

    # SSL base directory anchor. Only its DIRECTORY is used: tenant CAs,
    # per-tenant leaf certificates, reverse-proxy keys and the endpoint
    # certificate are all materialised under Path.dirname(ca_cert_file).
    # No file is written at this path itself.
    ca_cert_file: "/var/lib/reactive_proxy/ssl/ca-cert.pem",

    # Directory for storing large request/response bodies
    body_storage_dir: "/var/lib/reactive_proxy/body_storage",

    # Root for MCP `save_to_file` exports (client paths are resolved inside it)
    mcp_export_dir: "/var/lib/reactive_proxy/mcp_exports"
  ]
```

### 2. Environment Variables

You can override the configuration using environment variables:

- `SSL_CERTS_DIR` - Directory for generated leaf certificates
- `CA_CERT_FILE` - Anchor for the SSL base directory (its directory part is what matters)
- `BODY_STORAGE_DIR` - Directory for storing large request/response bodies
- `MCP_EXPORT_DIR` - Root directory for MCP `save_to_file` exports

`CA_SERIAL_FILE` and `CA_SERIAL_BACKUP_FILE` are still accepted by the
configuration but nothing reads them: leaf certificates get a random 128-bit
serial, so there is no serial file.

Example:
```bash
export SSL_CERTS_DIR="/data/reactive_proxy/ssl/certs"
export CA_CERT_FILE="/data/reactive_proxy/ssl/ca-cert.pem"
export BODY_STORAGE_DIR="/data/reactive_proxy/bodies"
export MCP_EXPORT_DIR="/data/reactive_proxy/mcp_exports"
```

## Default Paths

If not configured, the following defaults are used:

- `ssl_certs_dir`: `priv/ssl/certs`
- `ca_cert_file`: `priv/ssl/ca-cert.pem` (so the SSL base directory is `priv/ssl`)
- `body_storage_dir`: `priv/body_storage`
- `mcp_export_dir`: `priv/mcp_exports`

## Storage Requirements

### SSL Certificates Directory
- Must be writable by the application
- Will automatically create subdirectories as needed
- Stores generated certificates for each domain

### SSL Base Directory
- Must be writable by the application
- There is no system-wide CA. Each tenant has its own CA, stored in the
  database and materialised under `<base>/tenants/<tenant_id>/` when it is
  needed; users download a tenant's CA from that tenant's page
- Reverse-proxy server keys and the secure-ingress endpoint certificate are
  materialised under the same base directory

### Body Storage Directory
- Must be writable by the application
- Stores request/response bodies larger than the inline threshold
  (`REACTIVE_PROXY_BODY_INLINE_THRESHOLD_BYTES`, default 64 KiB) when the
  domain qualifies for file storage; otherwise the stored body is truncated at
  the threshold
- Recorded traffic is organized by tenant and date:
  - HTTP bodies: `tenants/<tenant_id>/YYYY/MM/DD/<record_id>_<endpoint>.<ext>`
  - WebSocket payloads: `tenants/<tenant_id>/ws/YYYY/MM/DD/<message_id>_<endpoint>.dat`
  - Legacy layout still swept on cleanup: `<tenant_id>/{http,websocket}/<period>/`
- Mock response bodies live at `<tenant_id>/mock_response_*.bin`. They are
  configuration, not traffic, and retention never touches them.
- Traffic files are deleted when their partition is dropped by retention or
  dropped/truncated by hand from the tenant's Storage tab. Day directories are
  removed whole, so a partition reclaims every body recorded on its dates.

## Production Considerations

For production deployments:

1. **Persistent Storage**: Ensure storage directories are on persistent volumes, especially the body storage directory; recorded bodies exist nowhere else.

2. **Permissions**: The application user must have read/write permissions to all configured directories.

3. **Backup**: Tenant CAs live in the database; the files under the SSL base directory are materialised copies and are recreated on demand. Back up the database. If a tenant CA is lost, every client that trusts it must install its replacement.

4. **Disk Space**: Monitor disk usage for the body storage directory, especially if proxying large files.

5. **Docker/Kubernetes**: Mount volumes for storage directories to persist data across container restarts:
   ```yaml
   volumes:
     - /host/path/ssl:/var/lib/reactive_proxy/ssl
     - /host/path/bodies:/var/lib/reactive_proxy/body_storage
   ```

## Migration from Default Paths

If you have an existing installation and want to move storage to a different location:

1. Stop the application
2. Copy existing data from `priv/` to the new location
3. Update configuration with new paths
4. Restart the application

Example:
```bash
# Stop the application
systemctl stop reactive_proxy

# Copy existing data
cp -r priv/ssl /var/lib/reactive_proxy/
cp -r priv/body_storage /var/lib/reactive_proxy/

# Update configuration (see above)
# Restart the application
systemctl start reactive_proxy
```