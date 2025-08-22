defmodule AliveProxyWeb.ProxyMonitorLiveTest do
  use AliveProxyWeb.ConnCase

  describe "streaming behavior verification" do
    test "stream operations use at: 0 for newest-first ordering" do
      # This test verifies that the code uses at: 0 parameter
      # We can verify this by checking the actual source code
      # Read the source file and verify the at: 0 parameter is present
      {:ok, source} = File.read("lib/alive_proxy_web/live/proxy_monitor_live.ex")

      # Check that new exchange handler uses at: 0 (handles multi-line)
      assert source =~ ~r/stream_insert\(:http_exchanges.*\s+at:\s*0/s

      # Check that response update uses at: 0 (handles multi-line)
      assert source =~ ~r/stream_insert\(:http_exchanges, updated_exchange,\s+at:\s*0/s
    end

    test "proxy server does not start in test environment" do
      # Verify that the proxy server is not started in test environment
      # This prevents port conflicts when running tests
      {:ok, source} = File.read("lib/alive_proxy/application.ex")

      # Check that the application conditionally starts the proxy server
      assert source =~ ~r/if Mix\.env\(\) != :test/
      assert source =~ ~r/AliveProxy\.Proxy\.HttpProxyServer/
    end
  end
end
