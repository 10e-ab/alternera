defmodule ReactiveProxy.SystemTest.Case do
  @moduledoc """
  ExUnit case template for system tests.

  Provides common setup for system tests including:
  - TestServer mock server per test
  - Pre-configured system test tenant and proxy user
  - Helper functions for making proxy requests

  IMPORTANT: System tests must NEVER create random tenants!
  All tests use the pre-configured system test tenant (127.0.0.3).

  ## Usage

      defmodule MySystemTest do
        use ReactiveProxy.SystemTest.Case

        test "records exchange correctly", %{tenant: tenant} do
          TestServer.add("/api/test",
            via: :get,
            to: fn conn -> Plug.Conn.send_resp(conn, 200, ~s({"status": "ok"})) end
          )

          {response, test_id} = make_proxy_request(to: test_url("/api/test"))
          assert response.status == 200

          exchange = wait_for_exchange_by_test_id(tenant.id, test_id)
          assert exchange.status_code == 200
        end
      end
  """

  use ExUnit.CaseTemplate

  alias ReactiveProxy.SystemTest.IntegrationTestHelper
  alias ReactiveProxy.SystemTest.DbVerifier

  using do
    quote do
      import ReactiveProxy.SystemTest.Case
      import ReactiveProxy.SystemTest.DbVerifier
      import ReactiveProxy.SystemTest.MockUpstream

      alias ReactiveProxy.SystemTest.IntegrationTestHelper
    end
  end

  setup do
    # Start TestServer mock server
    TestServer.start()

    # Use the pre-configured system test tenant (127.0.0.3)
    # IMPORTANT: System tests must NEVER create random tenants!
    tenant = IntegrationTestHelper.get_system_test_tenant()
    proxy_user = IntegrationTestHelper.get_system_test_proxy_user()

    %{
      tenant: tenant,
      proxy_user: proxy_user
    }
  end

  @doc """
  Build a URL for the TestServer.
  """
  def test_url(path \\ "/") do
    TestServer.url(path)
  end

  @doc """
  Make a request through the proxy to the TestServer.

  Returns `{response, test_id}` tuple where test_id can be used
  to find the exchange in the database.
  """
  def make_proxy_request(opts) do
    IntegrationTestHelper.make_proxy_request(opts)
  end

  @doc """
  Wait for an exchange to be recorded in the database by test ID.

  ## Options
    - `:timeout` - Maximum time to wait in ms (default: 5000)
    - `:interval` - Polling interval in ms (default: 100)

  ## Examples

      # Wait for exchange by test ID
      exchange = wait_for_exchange_by_test_id(tenant.id, test_id)
  """
  def wait_for_exchange_by_test_id(tenant_id, test_id, opts \\ []) do
    IntegrationTestHelper.wait_for_exchange_by_test_id(tenant_id, test_id, opts)
  end

  @doc """
  Wait for an exchange to be recorded in the database.

  ## Options
    - `:timeout` - Maximum time to wait in ms (default: 2000)
    - `:interval` - Polling interval in ms (default: 100)

  ## Examples

      # Wait for any exchange
      exchange = wait_for_exchange(tenant.id)

      # Wait for exchange matching filter
      exchange = wait_for_exchange(tenant.id, fn ex -> ex.method == "POST" end)
  """
  def wait_for_exchange(tenant_id, filter_fn \\ fn _ -> true end, opts \\ []) do
    DbVerifier.wait_for_exchange(tenant_id, filter_fn, opts)
  end
end
