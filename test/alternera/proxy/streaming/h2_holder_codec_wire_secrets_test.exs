defmodule Alternera.Proxy.Streaming.H2HolderCodecWireSecretsTest do
  @moduledoc """
  The HTTP/2 door: a secret reference a Rewrite step puts in a header or
  the query reaches the upstream as the value, through the holder, and the
  recorded exchange shows the reference, never the exchange's token
  (`Pipelines.WireSecrets`). A reference the client wrote itself reaches
  the upstream as the text it wrote. A secret that cannot be sent in a
  header is answered with a 502 and nothing reaches the upstream.

  async: false — the rows are written by the application's recorder buffer,
  which reaches the test's sandbox only in shared mode.
  """
  use ExUnit.Case, async: false

  import Alternera.PipelineFactory, only: [insert_pipeline: 1]
  import Alternera.TenantVarFixtures
  import Alternera.TestHelpers, only: [create_tenant: 0, checkout_proxy_repos!: 0]

  alias Alternera.H2TestClient
  alias Alternera.Pipelines
  alias Alternera.Proxy.SiteCache
  alias Alternera.TrafficRepo

  defmodule EchoHeadPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      auth = conn |> Plug.Conn.get_req_header("authorization") |> List.first() || ""
      Plug.Conn.send_resp(conn, 200, "auth=#{auth};qs=#{conn.query_string}")
    end
  end

  defmodule ReportingPlug do
    @behaviour Plug

    @impl Plug
    def init(test_pid), do: test_pid

    @impl Plug
    def call(conn, test_pid) do
      send(test_pid, :upstream_reached)
      Plug.Conn.send_resp(conn, 200, "reached")
    end
  end

  defp insert_header_secret_pipeline(tenant_id) do
    insert_pipeline(%{
      tenant_id: tenant_id,
      name: "secrets",
      host_pattern: "*",
      enabled: true,
      on_receive: [
        %{
          "plugin" => "rewrite",
          "settings" => %{
            "rewrites" => [
              %{"type" => "headers", "set" => %{"Authorization" => "Bearer {{secret.TOKEN}}"}}
            ]
          }
        }
      ]
    })

    Pipelines.Engine.clear_cache(tenant_id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant_id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant_id)
  end

  defp await_row(tenant_id, attempts \\ 150) do
    result =
      TrafficRepo.query(
        "SELECT forwarded_url, request_headers FROM http_exchanges WHERE tenant_id = $1 LIMIT 1",
        [Ecto.UUID.dump!(tenant_id)]
      )

    case result do
      {:ok, %{rows: [[forwarded_url, headers]]}} ->
        %{forwarded_url: forwarded_url, headers: headers}

      _ when attempts > 0 ->
        Process.sleep(20)
        await_row(tenant_id, attempts - 1)

      other ->
        flunk("no recorded exchange: #{inspect(other)}")
    end
  end

  setup do
    checkout_proxy_repos!()
    :ok
  end

  @tag timeout: 15_000
  test "a secret in a header and the query reaches the upstream resolved, recorded as written" do
    tenant = create_tenant()
    create_variable(tenant.id, "TOKEN", "s3cr3t-value", secret: true)

    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "secrets",
      host_pattern: "*",
      enabled: true,
      on_receive: [
        %{
          "plugin" => "rewrite",
          "settings" => %{
            "rewrites" => [
              %{"type" => "headers", "set" => %{"Authorization" => "Bearer {{secret.TOKEN}}"}},
              %{"type" => "query", "add" => %{"key" => "{{secret.TOKEN}}"}}
            ]
          }
        }
      ]
    })

    Pipelines.Engine.clear_cache(tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)

    upstream_port = H2TestClient.start_bandit(EchoHeadPlug)
    conn = H2TestClient.connect(tenant.id, auth_info: %{})

    conn =
      H2TestClient.send_request(
        conn,
        1,
        H2TestClient.get_headers(
          "127.0.0.1:#{upstream_port}",
          "/orders?page=2&client=%7B%7Bsecret.TOKEN%7D%7D"
        )
      )

    {_conn, status, body, _headers} = H2TestClient.read_response(conn, 1)
    assert status == "200"
    assert body =~ "auth=Bearer s3cr3t-value"
    assert body =~ "key=s3cr3t-value"
    assert body =~ "page=2"
    assert body =~ "client=%7B%7Bsecret.TOKEN%7D%7D"

    row = await_row(tenant.id)
    serialized = Jason.encode!(row)
    refute serialized =~ "s3cr3t", "the secret was recorded: #{serialized}"
    refute serialized =~ ~r/secret\.TOKEN\.[A-Za-z0-9_-]{22}/, "a token was recorded"

    assert Enum.any?(row.headers, fn {name, value} ->
             String.downcase(name) == "authorization" and value == "Bearer {{secret.TOKEN}}"
           end)

    assert URI.decode_www_form(row.forwarded_url) =~ "key={{secret.TOKEN}}"
  end

  # D-7: a reverse HTTP/2 stream to a plain HTTP/1.1 upstream goes through
  # the H2->H1 bridge (`start_bridge_translator/8`), which reset the stream
  # with INTERNAL_ERROR where every other door answers 502.
  @tag timeout: 15_000
  test "a secret with a line break is refused for a header on the H2->H1 bridge with a 502" do
    tenant = create_tenant()
    create_variable(tenant.id, "TOKEN", "line\r\nInjected: yes", secret: true)
    insert_header_secret_pipeline(tenant.id)

    upstream_port = H2TestClient.start_bandit({ReportingPlug, self()})

    # The stream names its site, which must be the connection's pinned one
    # (this module is serial, so it may seed the named vhost table).
    site_id = Ecto.UUID.generate()
    site_host = "wire-secrets-#{System.unique_integer([:positive])}.test"
    SiteCache.init_tables()
    :ets.insert(:reverse_proxy_vhosts, {site_host, %{site_id: site_id, tenant_id: tenant.id}})
    on_exit(fn -> :ets.delete(:reverse_proxy_vhosts, site_host) end)

    conn =
      H2TestClient.connect(tenant.id,
        auth_info: %{},
        reverse: %{
          site_id: site_id,
          fixed_upstream: %{scheme: :http, host: "127.0.0.1", port: upstream_port},
          host_header_policy: :preserve,
          forward_headers: false,
          client_ip: "127.0.0.1"
        }
      )

    conn =
      H2TestClient.send_request(conn, 1, [
        {":method", "GET"},
        {":scheme", "https"},
        {":authority", site_host},
        {":path", "/orders"}
      ])

    {_conn, status, body, _headers} = H2TestClient.read_response(conn, 1)
    assert status == "502"
    assert body =~ "{{secret.TOKEN}}"
    refute body =~ "Injected"
    refute_received :upstream_reached

    {:ok, %{rows: [[status_code, termination]]}} =
      await_status(tenant.id)

    assert status_code == 502
    assert termination == "proxy_error"
  end

  defp await_status(tenant_id, attempts \\ 150) do
    result =
      TrafficRepo.query(
        "SELECT status_code, termination FROM http_exchanges WHERE tenant_id = $1 LIMIT 1",
        [Ecto.UUID.dump!(tenant_id)]
      )

    case result do
      {:ok, %{rows: [_]}} = found -> found
      _ when attempts > 0 -> Process.sleep(20) && await_status(tenant_id, attempts - 1)
      other -> flunk("no recorded exchange: #{inspect(other)}")
    end
  end
end
