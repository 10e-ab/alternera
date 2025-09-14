# ReactiveProxy

A powerful HTTP/HTTPS proxy with real-time traffic monitoring, mocking capabilities, and comprehensive request/response inspection.

## 🚀 Quick Start

### Option 1: Automated Setup (Recommended)
```bash
# Clone the repository
git clone https://github.com/yourusername/reactive_proxy.git
cd reactive_proxy

# Run the automated setup script
./scripts/setup.sh

# Start the application
make server
```

### Option 2: Docker + Local Mix (Recommended for Development)
```bash
# Clone the repository
git clone https://github.com/yourusername/reactive_proxy.git
cd reactive_proxy

# Start PostgreSQL in Docker
docker-compose -f docker-compose.simple.yml up -d

# Setup and run the app locally
mix setup
mix phx.server
```

### Option 3: Full Docker Setup
For a complete Docker deployment (takes longer to build):
```bash
# For development with hot reload
docker-compose -f docker-compose.dev.yml up

# For production-like setup
docker-compose up -d --build
```

For detailed Docker setup instructions, see [Docker Setup Guide](docs/DOCKER_SETUP.md).

### Option 4: Manual Setup
```bash
# Install dependencies and setup database
make setup

# Or do it step by step:
mix deps.get
mix ecto.setup
mix assets.setup

# Start the server
mix phx.server
```

## 📋 Prerequisites

- **Elixir** 1.15+ and **Erlang/OTP** 25+
- **PostgreSQL** 14+
- **Docker** and **Docker Compose** (optional)

### Installing Prerequisites

**macOS:**
```bash
brew install elixir postgresql@16
brew services start postgresql@16
```

**Ubuntu/Debian:**
```bash
# Add Erlang Solutions repository
wget https://packages.erlang-solutions.com/ubuntu/erlang_solutions.asc
sudo apt-key add erlang_solutions.asc
sudo apt-get update

# Install dependencies
sudo apt-get install elixir postgresql postgresql-contrib
sudo systemctl start postgresql
```

## 🔧 Configuration

1. **Environment Variables**: Copy `.env.example` to `.env` and update:
```bash
cp .env.example .env
# Edit .env with your settings
```

2. **Database**: Default configuration uses:
   - Username: `postgres`
   - Password: `postgres`
   - Database: `reactive_proxy_dev`

3. **Ports**:
   - Web Interface: `http://localhost:4000`
   - HTTP Proxy: `http://localhost:8888`

## 🎯 Getting Started

After setup, you can:

1. **Access the Web Interface**:
   - Navigate to [http://localhost:4000](http://localhost:4000)
   - Login with default credentials:
     - Email: `admin@example.com`
     - Password: `changeme123`
   - **⚠️ Important**: Change the password immediately after first login

2. **Configure Your HTTP Client**:
   - Set HTTP proxy to: `http://localhost:8888`
   - For HTTPS, the proxy will auto-generate certificates

3. **Monitor Traffic**:
   - Real-time traffic view at `/monitor`
   - Search historical data at `/search`
   - Configure settings at `/settings`

## 🧪 Testing

The project includes both unit tests and integration tests:

### Unit Tests
Run unit tests (default):
```bash
mix test                    # Run all unit tests
mix test test/path/to/file # Run specific test file
mix test --failed          # Re-run failed tests
```

### Integration Tests
Integration tests verify the proxy's behavior with real HTTP traffic. They require the proxy server to be running.

**Prerequisites:**
1. Start the proxy server: `mix phx.server` (must be running on port 8888)
2. The mock server will be started automatically if needed

**Running integration tests:**
```bash
# Run the integration test suite
elixir scripts/run_integration_tests.exs

# The script will:
# - Check that the proxy is running on port 8888
# - Start a mock server on port 9999 if needed
# - Run comprehensive HTTP proxy tests
# - Display results with pass/fail status
```

**ExUnit Integration Tests (Advanced):**
The project also includes ExUnit-based integration tests in `test/integration/`. These are excluded by default to prevent conflicts with the running server.

```bash
# Run ExUnit integration tests (requires special setup)
mix test --no-start --only integration
```

## 📦 Available Commands

```bash
# Development
make server         # Start Phoenix server
make run           # Start with IEx console
make test          # Run unit tests
make format        # Format code
make precommit     # Run pre-commit checks

# Database
make db.setup      # Create and migrate database
make db.reset      # Reset database
make db.seed       # Seed with initial data

# Docker
make docker.up     # Start with Docker Compose
make docker.down   # Stop services
make docker.logs   # View logs
make docker.shell  # Open container shell

# Utilities
make help          # Show all available commands
make check         # Check system requirements
```

## 🐳 Docker Development

For Docker-based development with hot reload:

```bash
# Start development environment (recommended)
docker-compose -f docker-compose.dev.yml up

# Or use the Makefile
make docker.dev

# For production-like environment
docker-compose up -d
```

**Note:** The development setup mounts your local code for hot reload, while the production setup builds a complete image.

## 🔒 Security Notes

- User registration is disabled by default
- Additional users must be created through the admin interface
- SSL certificates are auto-generated for HTTPS interception
- Sensitive data can be masked using the Data Masking feature

## Configuration

### Proxy Timeouts

ReactiveProxy supports configurable timeouts for different phases of request processing. By default, the proxy allows up to 10 minutes for upstream responses while using shorter timeouts for client connections.

Key timeout settings:
- **Client timeouts**: 30s for initial request, 60s for body upload
- **Upstream timeouts**: 10 minutes for response, 30s for connection
- **Tunnel timeouts**: 30s idle timeout for HTTPS CONNECT tunnels

See [Timeout Configuration Documentation](docs/TIMEOUT_CONFIGURATION.md) for detailed configuration options and examples.

## Todo List

- [x] Add support for allow/block lists for url to save large payloads for
- [ ] Add support running request again in the UI
- [x] When a ssl termination fails we should save a reponse with status 0 or at least someting to indicate that we changed to a "tunnel" mode
- [x] Add json and xml prettify to the UI in expanded view
- [x] Add or use both Request timestamp and Response timestamp in the UI
- [x] Add support for searching in all text fields. That is request url, request body, response body, request headers, response headers, method, status code, etc.
- [X] Make components for the table view and request/response view
- [ ] Add some sort of rate limiting to the UI
- [ ] Add some sort of rate limiting to the Proxy.
- [ ] Add fallback to pass through mode if the proxy is receiving to many requests
- [ ] Add support for http2
- [ ] Investigate search performance and posibly redesign the table structure.
- [x] Should we save the query params and headers as text or json?
- [ ] The logic for searching should be shared between the Search and the MCP tool
- [x] Add Redact support
- [x] Investigate parameters to the datamasker, cant we just read all the setting in the DataMasker module?
- [x] Check if we have a truncated column in the database, if so we should not display it in the UI and expose it in the MCP tool
- [ ] Add support to MCP to get/download large payloads/files(if possible)
- [x] Make app multitenant
- [X] Support for proxy authentication
- [ ] Can/Do we support socket reuse so that the we dont have to authenticate the socket for every request?
- [x] Rename simple_server to something more descriptive
- [ ] Use module attributes for the common settings
- [x] Investigate select queries on receiving requests/responses
- [x] When LiveView is rendering the table in /monitor it should not load the details of the request/response. Only the content of the table. The details should be loaded when the user clicks on a row.
- [ ] Can we use the table component when creating our custom request/response view?
- [ ] We should support chunked responses from the proxy
- [ ] Investigate live view memory usage, it seems to high
- [X] Don't insert on request, only on response. But keep the broadcast on request.
- [x] The top part of the UI should be fixed when scrolling -- No its good enough that we have the notifications fixed
- [ ] The proxy authentication it not showing up in the UI if there is proxy authentication created
- [ ] Add support for showing ssl error messages in the UI
- [ ] Show then bypass/proxy mode gets triggerg in the UI
- [ ] Maybe even log all the bypass requests/reponses?
- [ ] Add support for mlts authentication?
- [ ] Create a local proxy forwarder app that can be used to forward and authenticate and encrypt http requests to the proxy in the cloud. This app should be easy to deploy and use. Maybe we should write it in go or rust?
- [x] The flash need to be more visible in the UI
- [ ] Why do we have authorize?: false all over the place?
- [ ] When a user enable Enable permanent data redaction we should show the input fields for the redaction parameters immediately, not after save settings and reload
- [ ] Add action menu on the details view for "Add to mock" "Ignore host" ...
- [X] There should be a visual difference between the header and the hover state of the table
- [ ] Rename "Monitor" to "Live Monitor" or "Live Traffic" or "Live"
- [ ] Add more stats to the monitor page
- [ ] Add timeline view to the search page. So you can see the traffic over time in a graph
- [ ] Add an admin dashboard with stats and graphs
- [ ] Review how we log errors, a lot of the error arent logged at all
- [ ] Not sure that the resend invite link is working
- [ ] When a user receives an invite email and clicks the link it should take them to a page where they can set their password and login
- [ ] Show the username/email and its role in the top right corner when logged in
- [ ] Add a unified search search input and use that all over the place. Then have an "Show advenced search" link that shows you to the advanced search page
- [ ] SHould we combine the search and monitor page?
- [X] Add button under Tenants to delete all Exchanges/requests/Responses for a tenant
- [x] Rename to Reactive Proxy? Or Active Proxy? Tag line (Inspect • Assert • Mock • Simulate)
- [ ] Create new api key is broken
- [X] Raw/prettify toggle is not working
- [X] Change to async for the proxy request/response recordings
- [x] Can we have different certificates for different tenants?
- [x] Use different folders for saving data for different tenants
- [ ] Flip the order so that default is not to record request/response body
- [x] Flip the order so that default is not to save large payloads
- [ ] We need to add passthrough/bypass logging or aggregate stats to the UI
- [ ] JsonFormatter is not a component
- [ ] We have a lot of similar code i search and monitor, can we reuse it somehow
- [ ] We have client_expanded_row and expand_row event handlers, do we need both
- [ ] Make sure that we dont silently drop errors



- [ ] Add default values for mask parameters in settings page
  - Should include common mask headers like: authorization, cookie, x-api-key, x-auth-token
  - Should include common mask query params like: token, api_key, password, secret, access_token
  - Consider adding a "Load Defaults" button or checkbox to pre-populate these values

- [x] Add regex-based body filtering for data masking
  - ✅ Added mask_body_patterns field to Settings schema
  - ✅ Implemented regex pattern matching in DataMasker module
  - ✅ Added UI for configuring regex patterns in settings page
  - ✅ Applied masking to all body displays (request/response, collapsible and modal views)
  - ✅ Protected search functionality from searching on masked body content
  - ✅ Supports patterns like `client_secret=[^&\s]+` for OAuth and `"password":\s*"[^"]*"` for JSON


## Learn more

* Official website: https://www.phoenixframework.org/
* Guides: https://hexdocs.pm/phoenix/overview.html
* Docs: https://hexdocs.pm/phoenix
* Forum: https://elixirforum.com/c/phoenix-forum
* Source: https://github.com/phoenixframework/phoenix
