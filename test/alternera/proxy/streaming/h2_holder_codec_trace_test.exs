defmodule Alternera.Proxy.Streaming.H2HolderCodecTraceTest do
  @moduledoc """
  The HTTP/2 door adopts a valid `traceparent`'s trace-id as the stream's
  trace (`Proxy.TraceContext`, spec 054 FR-003) at both front doors, and
  every kind of row it records carries it: an upstream answer, a pipeline's
  own answer, a failed upstream. The field reaches the upstream as the
  client sent it. An invalid or absent one leaves `trace_id` nil.

  async: false — the rows are written by the application's recorder buffer,
  which reaches the test's sandbox only in shared mode.
  """
  use ExUnit.Case, async: false

  import Alternera.PipelineFactory, only: [insert_pipeline: 1]
  import Alternera.TestHelpers, only: [create_tenant: 0, checkout_proxy_repos!: 0]

  alias Alternera.H2TestClient
  alias Alternera.Pipelines
  alias Alternera.Proxy.SiteCache
  alias Alternera.ReverseProxyTestHelpers, as: RP
  alias Alternera.TrafficRepo

  @traceparent "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"
  @trace_uuid "4bf92f35-77b3-4da6-a3ce-929d0e0e4736"

  defmodule EchoTracePlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      seen = conn |> Plug.Conn.get_req_header("traceparent") |> Enum.join("|")
      Plug.Conn.send_resp(conn, 200, "traceparent=" <> seen)
    end
  end

  # A reverse stream names its site, which must be the connection's pinned
  # one: seeded in the named vhost table (this module is serial).
  @site_id "5e1f2a3b-4c5d-4e6f-8a9b-0c1d2e3f4a5b"
  @site_host "traced-site.h2-trace.test"

  setup do
    checkout_proxy_repos!()
    SiteCache.init_tables()
    :ets.insert(:reverse_proxy_vhosts, {@site_host, %{site_id: @site_id, tenant_id: "t"}})
    on_exit(fn -> :ets.delete(:reverse_proxy_vhosts, @site_host) end)
    :ok
  end

  defp connect(:forward, tenant_id, _upstream_port),
    do: H2TestClient.connect(tenant_id, auth_info: %{})

  defp connect(:reverse, tenant_id, upstream_port) do
    H2TestClient.connect(tenant_id,
      auth_info: %{},
      reverse: %{
        site_id: @site_id,
        fixed_upstream: %{scheme: :http, host: "127.0.0.1", port: upstream_port},
        host_header_policy: :preserve,
        forward_headers: false,
        client_ip: "127.0.0.1"
      }
    )
  end

  # A forward stream names its upstream in `:authority`; a reverse one names
  # the connection's pinned site.
  defp head(:forward, upstream_port, extra),
    do: H2TestClient.get_headers("127.0.0.1:#{upstream_port}", "/traced") ++ extra

  defp head(:reverse, _upstream_port, extra),
    do:
      [{":method", "GET"}, {":scheme", "https"}, {":authority", @site_host}, {":path", "/traced"}] ++
        extra

  defp request(door, tenant_id, upstream_port, extra) do
    conn = connect(door, tenant_id, upstream_port)
    conn = H2TestClient.send_request(conn, 1, head(door, upstream_port, extra))
    {_conn, status, body, _headers} = H2TestClient.read_response(conn, 1)
    {status, body}
  end

  defp await_trace(tenant_id, attempts \\ 150) do
    case TrafficRepo.query(
           "SELECT trace_id FROM http_exchanges WHERE tenant_id = $1",
           [Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: [[trace_id]]}} ->
        trace_id && Ecto.UUID.load!(trace_id)

      {:ok, %{rows: []}} when attempts > 0 ->
        Process.sleep(20)
        await_trace(tenant_id, attempts - 1)

      other ->
        flunk("expected one recorded exchange: #{inspect(other)}")
    end
  end

  for door <- [:forward, :reverse] do
    describe "#{door} door" do
      @door door

      @tag timeout: 15_000
      test "an upstream answer: the trace is adopted and the field forwarded as sent" do
        tenant = create_tenant()
        upstream_port = H2TestClient.start_bandit(EchoTracePlug)

        {status, body} = request(@door, tenant.id, upstream_port, [{"traceparent", @traceparent}])

        assert status == "200"
        assert body == "traceparent=" <> @traceparent
        assert await_trace(tenant.id) == @trace_uuid
      end

      @tag timeout: 15_000
      test "the tenant's correlation header is recorded" do
        tenant = RP.set_correlation_header!(create_tenant(), "X-Correlation-ID")
        upstream_port = H2TestClient.start_bandit(EchoTracePlug)
        extra = [{"x-correlation-id", "order-4711"}]

        assert {"200", _body} = request(@door, tenant.id, upstream_port, extra)
        assert RP.await_recorded_exchange(tenant.id, "/traced").correlation_id == "order-4711"
      end

      @tag timeout: 15_000
      test "a pipeline's own answer carries the trace" do
        tenant = create_tenant()

        insert_pipeline(%{
          tenant_id: tenant.id,
          name: "answers",
          host_pattern: "*",
          enabled: true,
          on_receive: [
            %{
              "plugin" => "respond",
              "settings" => %{
                "status" => "201",
                "body" => "local",
                "content_type" => "text/plain"
              }
            }
          ]
        })

        Pipelines.Engine.clear_cache(tenant.id)
        Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
        Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)

        upstream_port = H2TestClient.start_bandit(EchoTracePlug)

        {status, _body} =
          request(@door, tenant.id, upstream_port, [{"traceparent", @traceparent}])

        assert status == "201"
        assert await_trace(tenant.id) == @trace_uuid
      end

      @tag timeout: 15_000
      @tag :capture_log
      test "a failed upstream carries the trace" do
        tenant = create_tenant()

        upstream_port = RP.refused_port()
        conn = connect(@door, tenant.id, upstream_port)

        # The forward door answers 502; the reverse door's H2->H1 bridge
        # resets the stream. Either way the row is recorded with the trace.
        _conn =
          H2TestClient.send_request(
            conn,
            1,
            head(@door, upstream_port, [{"traceparent", @traceparent}])
          )

        assert await_trace(tenant.id) == @trace_uuid
      end

      @tag timeout: 15_000
      test "an invalid traceparent is not adopted and is forwarded as sent" do
        tenant = create_tenant()
        upstream_port = H2TestClient.start_bandit(EchoTracePlug)
        invalid = "00-4BF92F3577B34DA6A3CE929D0E0E4736-00f067aa0ba902b7-01"

        {_status, body} = request(@door, tenant.id, upstream_port, [{"traceparent", invalid}])

        assert body == "traceparent=" <> invalid
        assert await_trace(tenant.id) == nil
      end

      @tag timeout: 15_000
      test "no traceparent leaves the trace nil" do
        tenant = create_tenant()
        upstream_port = H2TestClient.start_bandit(EchoTracePlug)

        {status, _body} = request(@door, tenant.id, upstream_port, [])

        assert status == "200"
        assert await_trace(tenant.id) == nil
      end
    end
  end
end
