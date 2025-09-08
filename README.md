# ReactiveProxy

## Initial Setup

To start your Phoenix server:

* Run `mix setup` to install and setup dependencies
* Create the initial admin user by running `mix run priv/repo/seeds.exs`
  - Default credentials: `admin@example.com` / `changeme123`
  - **IMPORTANT:** Change the password immediately after first login
* Start Phoenix endpoint with `mix phx.server` or inside IEx with `iex -S mix phx.server`

Now you can visit [`localhost:4000`](http://localhost:4000) from your browser.

Note: User registration is disabled by default. Additional users must be created through other means (e.g., admin interface or custom scripts).

Ready to run in production? Please [check our deployment guides](https://hexdocs.pm/phoenix/deployment.html).

## Configuration

### Proxy Timeouts

ReactiveProxy supports configurable timeouts for different phases of request processing. By default, the proxy allows up to 10 minutes for upstream responses while using shorter timeouts for client connections.

Key timeout settings:
- **Client timeouts**: 30s for initial request, 60s for body upload
- **Upstream timeouts**: 10 minutes for response, 30s for connection
- **Tunnel timeouts**: 30s idle timeout for HTTPS CONNECT tunnels

See [Timeout Configuration Documentation](docs/TIMEOUT_CONFIGURATION.md) for detailed configuration options and examples.

## Todo List

- [ ] Add support for allow/block lists for url to save large payloads for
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
- [ ] Flip the order so that default is not to save large payloads
- [ ] We need to add passthrough/bypass logging or aggregate stats to the UI
- [ ] JsonFormatter is not a component
- [ ] We have a lot of similar code i search and monitor, can we reuse it somehow
- [ ] We have client_expanded_row and expand_row event handlers, do we need both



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
