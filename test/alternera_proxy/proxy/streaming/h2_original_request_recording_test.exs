defmodule AlterneraProxy.Proxy.Streaming.H2OriginalRequestRecordingTest do
  @moduledoc """
  The H2 codec records a request head as forwarded; when a pipeline changed
  it, the head as the client sent it is kept in `original_request`
  (`Proxy.OriginalRequest`).

  async: false — the rows are written by the application's recorder buffer,
  which reaches the test's sandbox only in shared mode.
  """

  use ExUnit.Case, async: false

  import AlterneraProxy.H2TestClient
  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.TrafficRepo

  defmodule EchoPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      {:ok, _body, conn} = Plug.Conn.read_body(conn)
      Plug.Conn.send_resp(conn, 200, "ok")
    end
  end

  setup do
    AlterneraProxy.TestHelpers.checkout_proxy_repos!()
    tenant = AlterneraProxy.TestHelpers.create_tenant()

    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "add a header",
      host_pattern: "127.0.0.1",
      enabled: true,
      priority: 10,
      conditions: [],
      request_transformations: [%{"type" => "headers", "set" => %{"x-added" => "1"}}]
    })

    Pipelines.Engine.clear_cache(tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)

    {:ok, tenant: tenant, authority: "127.0.0.1:#{start_bandit({EchoPlug, []})}"}
  end

  defp await_recorded_head(tenant_id, attempts \\ 150) do
    result =
      TrafficRepo.query(
        "SELECT request_headers, original_request FROM http_exchanges WHERE tenant_id = $1 LIMIT 1",
        [Ecto.UUID.dump!(tenant_id)]
      )

    case result do
      {:ok, %{rows: [[headers, original]]}} ->
        {headers, original}

      _ when attempts > 0 ->
        Process.sleep(20)
        await_recorded_head(tenant_id, attempts - 1)

      other ->
        flunk("no recorded exchange: #{inspect(other)}")
    end
  end

  test "the head as the client sent it is kept next to the forwarded one", ctx do
    conn = connect(ctx.tenant.id, auth_info: %{})
    conn = send_request(conn, 1, post_headers(ctx.authority, "/orders"), "order")
    {_conn, "200", _body, _headers} = read_response(conn, 1)

    {headers, original} = await_recorded_head(ctx.tenant.id)

    assert Enum.any?(headers, fn {name, value} ->
             String.downcase(name) == "x-added" and value == "1"
           end)

    assert %{"method" => "POST", "url" => url, "headers" => original_headers} = original
    assert url =~ "/orders"
    refute Enum.any?(original_headers, fn {name, _} -> String.downcase(name) == "x-added" end)
  end
end
