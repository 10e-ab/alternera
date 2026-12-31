# Storage Configuration

Alternera allows you to configure where certificates, large request/response bodies and MCP exports are stored. By default, these are stored under the `priv` directory, but you can customize the locations for production deployments.

## Configuration Options

Storage paths can be configured in two ways:

### 1. Application Configuration

In your `config/config.exs` or `config/runtime.exs`:

```elixir
config :alternera,
  storage_paths: [
    # Reverse-proxy server certificates and keys are materialised under
    # <ssl_certs_dir>/reverse. Keep it inside the SSL base directory.
    ssl_certs_dir: "/var/lib/alternera/ssl/certs",

    # SSL base directory anchor. Only its DIRECTORY is used: tenant CAs,
    # per-tenant leaf certificates and the endpoint certificate are all
    # materialised under Path.dirname(ca_cert_file). No file is written at
    # this path itself.
    ca_cert_file: "/var/lib/alternera/ssl/ca-cert.pem",

    # Directory for storing large request/response bodies
    body_storage_dir: "/var/lib/alternera/body_storage",

    # Root for MCP `save_to_file` exports (client paths are resolved inside it)
    mcp_export_dir: "/var/lib/alternera/mcp_exports"
  ]
```

### 2. Environment Variables

You can override the configuration using environment variables:

- `SSL_CERTS_DIR` - Directory holding the reverse-proxy server certificates and keys (in its `reverse/` subdirectory)
- `CA_CERT_FILE` - Anchor for the SSL base directory (its directory part is what matters)
- `BODY_STORAGE_DIR` - Directory for storing large request/response bodies
- `MCP_EXPORT_DIR` - Root directory for MCP `save_to_file` exports

There is no CA serial file: leaf certificates get a random 128-bit serial.

Example:
```bash
export SSL_CERTS_DIR="/data/alternera/ssl/certs"
export CA_CERT_FILE="/data/alternera/ssl/ca-cert.pem"
export BODY_STORAGE_DIR="/data/alternera/bodies"
export MCP_EXPORT_DIR="/data/alternera/mcp_exports"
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
- Is created at startup if it does not exist
- Reverse-proxy server certificates are materialised from the database into
  `<ssl_certs_dir>/reverse/` as `<certificate_id>.cert.pem` and
  `<certificate_id>.key.pem`. The directory is set to mode `0700` and each
  key file to `0600`
- The leaf certificates minted for intercepted hosts are not stored here:
  they live with their tenant CA under the SSL base directory

### SSL Base Directory
- Must be writable by the application
- There is no system-wide CA. Each tenant has its own CA, stored in the
  database and materialised under `<base>/tenants/<tenant_id>/` when it is
  needed, together with the leaf certificates it signs; users download a
  tenant's CA from that tenant's page
- The secure-ingress endpoint certificate is materialised under
  `<base>/endpoint/`
- Reverse-proxy server keys are **not** here; they follow `ssl_certs_dir`
  (above). With the default paths that directory is inside the base
  directory, so one volume covers both

### Body Storage Directory
- Must be writable by the application
- Stores request/response bodies larger than the inline threshold
  (`ALTERNERA_BODY_INLINE_THRESHOLD_BYTES`, default 64 KiB) when the
  domain is listed in the tenant's large-payload file storage setting;
  otherwise the stored body is truncated at the threshold
- Recorded traffic is organized by tenant and date:
  - HTTP bodies: `tenants/<tenant_id>/YYYY/MM/DD/<record_id>-<request|response>_<endpoint>.<ext>`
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

4. **Disk Space**: Each tenant's body files are limited (50 GB by default), and large bodies are cut short while less than 5 GB of the disk is free; `docs/user/installing.md` lists the `ALTERNERA_STORAGE_*` variables. Size the disk for your tenants' limits together, or monitor it.

5. **Docker/Kubernetes**: Mount volumes for storage directories to persist data across container restarts. The paths on the right are whatever the configuration above names:
   ```yaml
   volumes:
     - /host/path/ssl:/var/lib/alternera/ssl
     - /host/path/bodies:/var/lib/alternera/body_storage
   ```

## Migration from Default Paths

If you have an existing installation and want to move storage to a different location:

1. Stop the application
2. Copy existing data from `priv/` to the new location
3. Update configuration with new paths
4. Restart the application

Recorded exchanges and mocks store the path of their body file, and a path
outside the configured body storage directory is refused when it is read
back. Bodies recorded before the move therefore stay unreadable even after
the files are copied, unless the new directory resolves to the same absolute
path as the old one. Recorded traffic ages out with retention; mock bodies
stored as files have to be uploaded again.

Example:
```bash
# Stop the application
systemctl stop alternera

# Copy existing data
cp -r priv/ssl /var/lib/alternera/
cp -r priv/body_storage /var/lib/alternera/

# Update configuration (see above)
# Restart the application
systemctl start alternera
```