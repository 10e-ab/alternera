defmodule AlterneraProxy.Proxy.Streaming.SecretScanSkipTest do
  @moduledoc """
  Both forward doors: an exchange no pipeline step wrote a secret into is
  never searched for a stamped reference (`Pipelines.WireSecrets`), neither
  where a test is matched against it nor where it is recorded, because its
  metadata says so (`Proxy.ExchangeMetadata`'s `secrets`). One a step wrote
  a secret into is searched, and its row says which part holds it.

  Nothing fails when a door forgets the skip but the time it costs (the
  throughput regression of 2026-10: a scan of every string of every request
  and row), so the search itself is watched: every process the exchange
  spawns is call-traced on `WireSecrets.unstamp_term/1`, the one function
  every search goes through.

  async: false — call tracing covers every process spawned while the test
  runs, and the rows are written by the application's recorder buffer,
  which reaches the test's sandbox only in shared mode.
  """
  use ExUnit.Case, async: false

  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]
  import AlterneraProxy.TenantVarFixtures
  import AlterneraProxy.TestHelpers, only: [create_tenant: 0, checkout_proxy_repos!: 0]

  alias AlterneraProxy.H2TestClient
  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Pipelines.WireSecrets
  alias AlterneraProxy.Proxy.Streaming.H1PoolForwarder
  alias AlterneraProxy.TrafficRepo

  defmodule OkPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts), do: Plug.Conn.send_resp(conn, 200, "ok")
  end

  setup do
    checkout_proxy_repos!()
    tenant = create_tenant()
    create_variable(tenant.id, "TOKEN", "s3cr3t-value", secret: true)

    # Each call's message names its caller, so a failure says who searched.
    :erlang.trace_pattern(
      {WireSecrets, :unstamp_term, 1},
      [{:_, [], [{:message, {:caller}}]}],
      [:local]
    )

    :erlang.trace(:new_processes, true, [:call, {:tracer, self()}])

    on_exit(fn ->
      :erlang.trace(:new_processes, false, [:call])
      :erlang.trace_pattern({WireSecrets, :unstamp_term, 1}, false, [:local])
    end)

    %{tenant: tenant}
  end

  defp header_pipeline(tenant, value) do
    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "header #{System.unique_integer([:positive])}",
      host_pattern: "*",
      enabled: true,
      on_receive: [
        %{
          "plugin" => "rewrite",
          "settings" => %{
            "rewrites" => [%{"type" => "headers", "set" => %{"X-Key" => value}}]
          }
        }
      ]
    })

    Pipelines.Engine.clear_cache(tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)
  end

  defp await_row(tenant_id, attempts \\ 150) do
    result =
      TrafficRepo.query(
        "SELECT metadata, request_headers FROM http_exchanges WHERE tenant_id = $1 LIMIT 1",
        [Ecto.UUID.dump!(tenant_id)]
      )

    case result do
      {:ok, %{rows: [[metadata, headers]]}} ->
        %{metadata: metadata, headers: headers}

      _ when attempts > 0 ->
        Process.sleep(20)
        await_row(tenant_id, attempts - 1)

      other ->
        flunk("no recorded exchange: #{inspect(other)}")
    end
  end

  # The callers of every search made so far.
  defp searches do
    receive do
      {:trace, _pid, :call, {WireSecrets, :unstamp_term, _args}, caller} -> [caller | searches()]
    after
      0 -> []
    end
  end

  # ── HTTP/1.1 ───────────────────────────────────────────────────────────

  defp h1_get(tenant) do
    upstream_port = H2TestClient.start_bandit(OkPlug)
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    parent = self()
    ref = make_ref()

    spawn_link(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 5_000)
      :gen_tcp.close(listener)
      :ok = :gen_tcp.controlling_process(sock, parent)
      send(parent, {ref, sock})
    end)

    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    inbound =
      receive do
        {^ref, sock} -> sock
      after
        2_000 -> raise "inbound accept timeout"
      end

    task =
      Task.async(fn ->
        H1PoolForwarder.handle_connection(inbound, tenant_id: tenant.id, upstream_scheme: :http)
      end)

    :ok =
      :gen_tcp.send(
        client,
        "GET /orders HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\nConnection: close\r\n\r\n"
      )

    response = recv_all(client)
    Task.await(task, 5_000)
    response
  end

  # A pipeline applied, so the row records where its time went, at both doors.
  defp without_pipeline_time(metadata) do
    {time, rest} = Map.pop(metadata, "pipeline_time")
    assert %{"match" => match, "request" => request, "response" => response} = time
    assert Enum.all?([match, request, response], &(is_integer(&1) and &1 >= 0))
    rest
  end

  defp recv_all(sock, acc \\ <<>>) do
    case :gen_tcp.recv(sock, 0, 2_000) do
      {:ok, bytes} -> recv_all(sock, acc <> bytes)
      {:error, _} -> acc
    end
  end

  describe "HTTP/1.1" do
    @tag timeout: 15_000
    test "a pipeline that writes no secret: the exchange is never searched", %{tenant: tenant} do
      header_pipeline(tenant, "plain")

      assert h1_get(tenant) =~ "200 OK"
      row = await_row(tenant.id)

      assert without_pipeline_time(row.metadata) == %{}
      assert row.headers["X-Key"] == "plain" or row.headers["x-key"] == "plain"
      assert searches() == []
    end

    @tag timeout: 15_000
    test "a pipeline that writes a secret into a header: searched, recorded as written", %{
      tenant: tenant
    } do
      header_pipeline(tenant, "{{secret.TOKEN}}")

      assert h1_get(tenant) =~ "200 OK"
      row = await_row(tenant.id)

      assert without_pipeline_time(row.metadata) == %{"secrets" => ["request_headers"]}
      key = row.headers["X-Key"] || row.headers["x-key"]
      assert key == "{{secret.TOKEN}}"
      assert searches() != []
    end
  end

  # ── HTTP/2 ─────────────────────────────────────────────────────────────

  defp h2_get(tenant) do
    upstream_port = H2TestClient.start_bandit(OkPlug)
    conn = H2TestClient.connect(tenant.id, auth_info: %{})

    conn =
      H2TestClient.send_request(
        conn,
        1,
        H2TestClient.get_headers("127.0.0.1:#{upstream_port}", "/orders")
      )

    {_conn, status, _body, _headers} = H2TestClient.read_response(conn, 1)
    status
  end

  describe "HTTP/2" do
    @tag timeout: 15_000
    test "a pipeline that writes no secret: the exchange is never searched", %{tenant: tenant} do
      header_pipeline(tenant, "plain")

      assert h2_get(tenant) == "200"
      row = await_row(tenant.id)

      assert without_pipeline_time(row.metadata) == %{}
      assert searches() == []
    end

    @tag timeout: 15_000
    test "a pipeline that writes a secret into a header: searched, recorded as written", %{
      tenant: tenant
    } do
      header_pipeline(tenant, "{{secret.TOKEN}}")

      assert h2_get(tenant) == "200"
      row = await_row(tenant.id)

      assert without_pipeline_time(row.metadata) == %{"secrets" => ["request_headers"]}
      assert row.headers["x-key"] == "{{secret.TOKEN}}"
      assert searches() != []
    end
  end
end
