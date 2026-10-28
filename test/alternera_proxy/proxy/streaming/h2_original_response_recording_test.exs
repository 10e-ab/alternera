defmodule AlterneraProxy.Proxy.Streaming.H2OriginalResponseRecordingTest do
  @moduledoc """
  The H2 codec records the response headers as returned; when a response
  step changed them, the headers as the upstream sent them are kept in
  `original_response` (`Proxy.OriginalResponse`).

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

      conn
      |> Plug.Conn.put_resp_header("x-upstream", "yes")
      |> Plug.Conn.send_resp(200, "ok")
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
      response_transformations: [
        %{"type" => "headers", "set" => %{"x-added" => "1"}, "remove" => ["x-upstream"]}
      ]
    })

    Pipelines.Engine.clear_cache(tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)

    {:ok, tenant: tenant, authority: "127.0.0.1:#{start_bandit({EchoPlug, []})}"}
  end

  defp await_recorded_head(tenant_id, attempts \\ 150) do
    result =
      TrafficRepo.query(
        "SELECT response_headers, original_response FROM http_exchanges WHERE tenant_id = $1 LIMIT 1",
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

  test "the upstream's headers are kept next to the returned ones", ctx do
    conn = connect(ctx.tenant.id, auth_info: %{})
    conn = send_request(conn, 1, post_headers(ctx.authority, "/orders"), "order")
    {_conn, "200", _body, _headers} = read_response(conn, 1)

    {headers, original} = await_recorded_head(ctx.tenant.id)
    names = headers |> Map.keys() |> Enum.map(&String.downcase/1)
    assert "x-added" in names
    refute "x-upstream" in names

    assert %{"headers" => original_headers} = original
    original_names = original_headers |> Map.keys() |> Enum.map(&String.downcase/1)
    assert "x-upstream" in original_names
    refute "x-added" in original_names
    refute Enum.any?(original_names, &String.starts_with?(&1, ":"))
  end
end
