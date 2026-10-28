defmodule AlterneraProxy.Proxy.Streaming.H2HolderCodecOverridesTest do
  @moduledoc """
  Pipeline configuration overrides on the HTTP/2 codec: a matched
  pipeline's `timeout_ms` bounds the idle window of the request-body floor the
  codec arms for the streams it reads itself, instead of the tenant's read
  timeout.

  `async: false` so the DataCase sandbox runs in SHARED mode — the codec
  runs in another process and reads the tenant's pipelines through Repo.
  """
  use AlterneraProxy.DataCase, async: false

  @moduletag :use_traffic_repo

  import AlterneraProxy.PipelineFactory
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.H2TestClient
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Proxy.Streaming.H2HpackCodecPair

  defmodule EchoPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      {:ok, body, conn} = Plug.Conn.read_body(conn, length: 1_000_000)
      Plug.Conn.send_resp(conn, 200, "echoed:" <> body)
    end
  end

  defp with_feature(enabled?, fun) do
    Licensing.put_test_override(:features, %{configuration_plugin: enabled?})

    try do
      fun.()
    after
      Licensing.delete_test_override(:features)
    end
  end

  # HEADERS without END_STREAM: a POST whose body never comes.
  defp open_stalled_upload(conn, sid, authority) do
    headers = [
      {":method", "POST"},
      {":scheme", "http"},
      {":authority", authority},
      {":path", "/upload"},
      {"content-length", "10"}
    ]

    {:ok, block, hpack} = H2HpackCodecPair.encode(conn.hpack, headers)
    :ok = :gen_tcp.send(conn.sock, H2TestClient.encode_frame(0x1, 0x4, sid, block))
    %{conn | hpack: hpack}
  end

  @tag timeout: 15_000
  test "a matched pipeline's timeout_ms bounds the request-body idle window" do
    tenant = create_tenant()

    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "short body window",
      host_pattern: "*",
      enabled: true,
      metadata: %{"timeout_ms" => 1_000}
    })

    Pipelines.Engine.clear_cache(tenant.id)

    upstream_port = H2TestClient.start_bandit(EchoPlug)

    with_feature(true, fn ->
      conn = H2TestClient.connect(tenant.id, upstream_scheme: :http)
      conn = open_stalled_upload(conn, 1, "127.0.0.1:#{upstream_port}")

      started = System.monotonic_time(:millisecond)
      {_conn, status, body, _headers} = H2TestClient.read_response(conn, 1)

      # The tenant's read timeout is tens of seconds; the override is 1s.
      assert status == "408"
      assert body =~ "not received in time"
      assert System.monotonic_time(:millisecond) - started < 4_000
    end)
  end
end
