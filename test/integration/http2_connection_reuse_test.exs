defmodule ReactiveProxy.Integration.Http2ConnectionReuseTest do
  @moduledoc """
  Integration test for HTTP/2 connection reuse functionality.
  Currently disabled as Http2ConnectionManager has been removed.
  """
  use ExUnit.Case, async: false

  # @proxy_port 8889
  # @test_tenant_id "test-tenant-001"

  setup_all do
    # Http2ConnectionManager has been removed - skip setup
    :ok
  end

  describe "HTTP/2 connection reuse" do
    @tag :skip
    test "reuses connection for multiple requests to same host" do
      # Test skipped - Http2ConnectionManager no longer exists
      :ok
    end

    @tag :skip
    test "creates separate connections for different tenants" do
      # Test skipped - Http2ConnectionManager no longer exists
      :ok
    end

    @tag :skip
    test "creates separate connections for different hosts" do
      # Test skipped - Http2ConnectionManager no longer exists
      :ok
    end

    @tag :skip
    test "proxy reuses HTTP/2 connections for actual requests" do
      # Test skipped - Http2ConnectionManager no longer exists
      :ok
    end
  end
end
