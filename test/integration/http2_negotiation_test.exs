defmodule ReactiveProxy.Integration.Http2NegotiationTest do
  use ReactiveProxy.IntegrationCase
  alias ReactiveProxy.Proxy.HttpClientV2

  @moduletag :integration
  @moduletag :http2

  describe "HTTP/2 protocol negotiation" do
    test "negotiates HTTP/2 when both client and server support it" do
      # Arrange: Create a mock HTTP/2 server endpoint
      server_url = "https://http2.pro/api/v1"

      # Act: Initiate connection with HTTP/2 support
      {:ok, conn} = HttpClientV2.connect(server_url, protocols: [:http2, :http1])

      # Assert: Connection should be upgraded to HTTP/2
      assert HttpClientV2.get_protocol(conn) == :http2
      assert HttpClientV2.get_version(conn) == "HTTP/2"
    end

    test "uses ALPN to negotiate HTTP/2 over TLS" do
      # Arrange: Configure ALPN protocols
      server_url = "https://httpbin.dev/get"
      alpn_protocols = ["h2", "http/1.1"]

      # Act: Connect with ALPN negotiation
      {:ok, conn} =
        HttpClientV2.connect(server_url,
          alpn_protocols: alpn_protocols,
          transport_options: [versions: [:"tlsv1.3", :"tlsv1.2"]]
        )

      # Assert: ALPN should negotiate h2 if available
      protocol = HttpClientV2.get_negotiated_protocol(conn)
      assert protocol in ["h2", "http/1.1"]
    end

    test "detects HTTP/2 support through upgrade header" do
      # Arrange: Server that advertises HTTP/2 upgrade
      server_url = "http://localhost:8888/test"

      # Act: Send initial request
      {:ok, response} =
        HttpClientV2.request(
          :get,
          server_url,
          [],
          "",
          check_upgrade: true
        )

      # Assert: Should detect upgrade availability
      upgrade_header = HttpClientV2.get_header(response, "upgrade")
      alt_svc_header = HttpClientV2.get_header(response, "alt-svc")

      assert upgrade_header == "h2c" or alt_svc_header =~ "h2"
    end

    test "maintains connection metadata for HTTP/2" do
      # Arrange
      server_url = "https://http2.golang.org/"

      # Act: Connect and get metadata
      {:ok, conn} = HttpClientV2.connect(server_url, protocols: [:http2])
      metadata = HttpClientV2.get_connection_metadata(conn)

      # Assert: Metadata should contain HTTP/2 specific info
      assert metadata.protocol == :http2
      assert metadata.max_concurrent_streams > 0
      assert metadata.window_size > 0
      assert metadata.frame_size > 0
    end

    test "handles prior knowledge HTTP/2 connections" do
      # Arrange: Direct HTTP/2 without upgrade
      server_url = "http://localhost:8888"

      # Act: Connect with prior knowledge
      {:ok, conn} =
        HttpClientV2.connect(server_url,
          prior_knowledge: :http2,
          protocols: [:http2]
        )

      # Assert: Should connect directly with HTTP/2
      assert HttpClientV2.get_protocol(conn) == :http2
      refute HttpClientV2.required_upgrade?(conn)
    end

    test "negotiates settings frame exchange" do
      # Arrange
      server_url = "https://http2.pro/api/v1"

      # Act: Connect and exchange settings
      {:ok, conn} = HttpClientV2.connect(server_url, protocols: [:http2])
      {:ok, settings} = HttpClientV2.get_remote_settings(conn)

      # Assert: Should have exchanged SETTINGS frames
      assert settings.header_table_size > 0
      assert settings.max_concurrent_streams > 0
      assert settings.initial_window_size > 0
      assert settings.max_frame_size >= 16_384
      assert settings.enable_push in [0, 1]
    end
  end
end
