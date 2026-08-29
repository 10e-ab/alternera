# Storage Configuration

ReactiveProxy allows you to configure where certificates and large request/response bodies are stored. By default, these are stored under the `priv` directory, but you can customize the locations for production deployments.

## Configuration Options

Storage paths can be configured in two ways:

### 1. Application Configuration

In your `config/config.exs` or `config/runtime.exs`:

```elixir
config :reactive_proxy,
  storage_paths: [
    # Directory for storing SSL certificates
    ssl_certs_dir: "/var/lib/reactive_proxy/ssl/certs",
    
    # CA certificate file
    ca_cert_file: "/var/lib/reactive_proxy/ssl/ca-cert.pem",
    
    # CA serial number file
    ca_serial_file: "/var/lib/reactive_proxy/ssl/ca-cert.srl",
    ca_serial_backup_file: "/var/lib/reactive_proxy/ssl/ca-cert.srl.backup",
    
    # Directory for storing large request/response bodies
    body_storage_dir: "/var/lib/reactive_proxy/body_storage"
  ]
```

### 2. Environment Variables

You can override the configuration using environment variables:

- `SSL_CERTS_DIR` - Directory for storing generated SSL certificates
- `CA_CERT_FILE` - Path to the CA certificate file
- `CA_SERIAL_FILE` - Path to the CA serial number file
- `CA_SERIAL_BACKUP_FILE` - Path to the CA serial backup file
- `BODY_STORAGE_DIR` - Directory for storing large request/response bodies

Example:
```bash
export SSL_CERTS_DIR="/data/reactive_proxy/ssl/certs"
export CA_CERT_FILE="/data/reactive_proxy/ssl/ca-cert.pem"
export CA_SERIAL_FILE="/data/reactive_proxy/ssl/ca-cert.srl"
export CA_SERIAL_BACKUP_FILE="/data/reactive_proxy/ssl/ca-cert.srl.backup"
export BODY_STORAGE_DIR="/data/reactive_proxy/bodies"
```

## Default Paths

If not configured, the following defaults are used:

- `ssl_certs_dir`: `priv/ssl/certs`
- `ca_cert_file`: `priv/ssl/ca-cert.pem`
- `ca_serial_file`: `priv/ssl/ca-cert.srl`
- `ca_serial_backup_file`: `priv/ssl/ca-cert.srl.backup`
- `body_storage_dir`: `priv/body_storage`

## Storage Requirements

### SSL Certificates Directory
- Must be writable by the application
- Will automatically create subdirectories as needed
- Stores generated certificates for each domain

### CA Certificate File
- Must be readable by the application
- Will be created if it doesn't exist on first run
- This is the certificate users need to install in their browsers

### Body Storage Directory
- Must be writable by the application
- Stores large request/response bodies (>64KB)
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

1. **Persistent Storage**: Ensure storage directories are on persistent volumes, especially for the CA certificate and serial files.

2. **Permissions**: The application user must have read/write permissions to all configured directories.

3. **Backup**: Regular backups of the CA certificate and key are critical. If lost, all browsers will need to reinstall the new CA certificate.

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