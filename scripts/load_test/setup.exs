# Load test configuration
# This file is loaded via Code.require_file from the main load_test.exs

defmodule LoadTest.Setup do
  @moduledoc """
  Configuration for load testing.
  Uses IP 127.0.0.4 for authentication to isolate load test traffic.

  The actual tenant/user setup is done via RPC in setup_load_test.sh
  because it requires the Phoenix application context.
  """

  @tenant_name "Load Test"
  @proxy_user_display_name "Load Test User"
  @load_test_ip "127.0.0.4"
  @load_test_ip_tuple {127, 0, 0, 4}

  def tenant_name, do: @tenant_name
  def proxy_user_display_name, do: @proxy_user_display_name
  def load_test_ip, do: @load_test_ip
  def load_test_ip_tuple, do: @load_test_ip_tuple
end
