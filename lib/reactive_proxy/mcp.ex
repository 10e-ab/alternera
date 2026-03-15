defmodule ReactiveProxy.Mcp do
  @moduledoc """
  MCP Domain for ReactiveProxy tools
  """

  use Ash.Domain,
    extensions: [AshAi],
    validate_config_inclusion?: false

  tools do
    tool :search_http_proxy_logs, ReactiveProxy.Mcp.ProxyTools, :search_http_proxy_logs do
      description """
      Search HTTP proxy traffic logs with advanced filtering.

      Supports filtering by:
      - HTTP methods (array of strings like ["GET", "POST"])
      - Status codes (string like "200", "2xx", "4xx")
      - URL content (string, supports | for OR: "google|microsoft")
      - Query parameters (string, supports | for OR)
      - Headers content (string, supports | for OR)
      - Body content (string, supports | for OR)
      - Response time ranges (integers in milliseconds)
      - Body size filters (strings like ">100KB", "<1MB")
      """
    end

    tool :get_http_exchange_body, ReactiveProxy.Mcp.ProxyTools, :get_http_exchange_body do
      description """
      Download the full body content for a specific HTTP exchange.

      This tool retrieves the complete request or response body for a given exchange ID.
      Use the search_http_proxy_logs tool first to find exchanges and check if full body
      content is available (body_info.full_body_available).

      Parameters:
      - exchange_id: UUID of the HTTP exchange
      - body_type: Either "request" or "response"

      Returns:
      - content: The full body content (text or Base64-encoded binary)
      - encoding: "text" or "base64"
      - content_type: MIME type
      - size: Original size in bytes
      - returned_size: Size of content returned (may be less if truncated to fit MCP limits)
      - is_truncated: Whether content was truncated
      - storage_type: How the body is stored (inline_text, inline_binary, or file)

      Note: Due to MCP protocol limits, responses are capped at ~1MB. For larger bodies,
      only a truncated version will be returned with a clear truncation indicator.
      """
    end

    # Testing tools
    tool :list_tests, ReactiveProxy.Mcp.TestingTools, :list_tests do
      description """
      List tests (mocks and spies) with optional filtering.

      Supports filtering by:
      - type: "mock" or "spy"
      - enabled: true or false
      - limit: maximum number of results (default 100)
      """
    end

    tool :get_test, ReactiveProxy.Mcp.TestingTools, :get_test do
      description """
      Get a specific test by ID.

      Returns the full test details including conditions, assertions, and response configuration.
      """
    end

    tool :create_test, ReactiveProxy.Mcp.TestingTools, :create_test do
      description """
      Create a new test (mock or spy).

      For mock tests, specify status_code and optionally response_headers, response_text_body.
      For spy tests, specify assertions configuration.
      Both types can use conditions for matching requests.
      """
    end

    tool :update_test, ReactiveProxy.Mcp.TestingTools, :update_test do
      description """
      Update an existing test.

      Only provided fields will be updated.
      """
    end

    tool :delete_test, ReactiveProxy.Mcp.TestingTools, :delete_test do
      description """
      Delete a test by ID.

      Returns confirmation of deletion.
      """
    end

    tool :list_test_executions, ReactiveProxy.Mcp.TestingTools, :list_test_executions do
      description """
      List test execution history with optional filtering.

      Shows when tests matched requests and their results.
      Supports filtering by test_id, execution_result (success/failure/error), and execution_type (mock/assert).
      """
    end

    tool :create_test_from_exchange, ReactiveProxy.Mcp.TestingTools, :create_test_from_exchange do
      description """
      Create a test from an existing HTTP exchange.

      This copies the request and response data from a captured HTTP exchange
      to create a new mock or spy test. Useful for quickly creating tests
      based on real traffic.

      Parameters:
      - exchange_id: UUID of the HTTP exchange to create test from
      - type: "mock" or "spy"
      - name: Optional custom name (auto-generated if not provided)
      - enabled: Whether test is active (default: true)
      - priority: Test ordering priority (default: 100)
      """
    end

    # Routing Rules tools
    tool :list_rules, ReactiveProxy.Mcp.RulesTools, :list_rules do
      description """
      List routing rules with optional filtering.

      Supports filtering by:
      - enabled: true or false
      - limit: maximum number of results (default 100)
      """
    end

    tool :get_rule, ReactiveProxy.Mcp.RulesTools, :get_rule do
      description """
      Get a specific routing rule by ID.

      Returns the full rule details including conditions and transformations.
      """
    end

    tool :create_rule, ReactiveProxy.Mcp.RulesTools, :create_rule do
      description """
      Create a new routing rule.

      Host pattern: Use "^.*example\\.com.*$" (regex) or "*example.com*" (glob)

      Conditions: [{"type": "path", "operator": "equals", "pattern": "/test"}]
      Transformations: [{"type": "headers", "add": {"X-Custom": "value"}}]

      See create_rule action for full format documentation.
      """
    end

    tool :update_rule, ReactiveProxy.Mcp.RulesTools, :update_rule do
      description """
      Update an existing routing rule.

      Only provided fields will be updated.
      """
    end

    tool :delete_rule, ReactiveProxy.Mcp.RulesTools, :delete_rule do
      description """
      Delete a routing rule by ID.

      Returns confirmation of deletion. Associated rule executions will also be deleted.
      """
    end

    tool :list_rule_executions, ReactiveProxy.Mcp.RulesTools, :list_rule_executions do
      description """
      List rule execution history with optional filtering.

      Shows when rules matched requests and their results.
      Supports filtering by rule_id, success status, and limit.
      """
    end

    # Session tools
    tool :list_my_tenants, ReactiveProxy.Mcp.SessionTools, :list_my_tenants do
      description """
      List the tenants accessible to the current API key.

      Returns tenant IDs, names, and your role in each. Use tenant IDs from this
      list when calling switch_tenant to change the active tenant context.
      """
    end

    tool :get_current_tenant, ReactiveProxy.Mcp.SessionTools, :get_current_tenant do
      description """
      Get the active tenant for the current MCP session.

      Returns the tenant ID, name, and your role. For tenant-scoped keys the
      active tenant is always the key's own tenant.
      """
    end

    tool :switch_tenant, ReactiveProxy.Mcp.SessionTools, :switch_tenant do
      description """
      Switch the active tenant for the current MCP session.

      Call list_my_tenants first to discover available tenant IDs and your role.
      Subsequent tool calls in this session will operate in the context of the
      selected tenant.

      Parameters:
      - tenant_id: UUID of the tenant to switch to (from list_my_tenants)
      """
    end
  end

  resources do
    resource ReactiveProxy.Mcp.ProxyTools
    resource ReactiveProxy.Mcp.TestingTools
    resource ReactiveProxy.Mcp.RulesTools
    resource ReactiveProxy.Mcp.SessionTools
  end
end
