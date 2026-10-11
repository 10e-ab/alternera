defmodule ReactiveProxy.Proxy.Streaming.H2HolderCodecWireSecretsTest do
  @moduledoc """
  The HTTP/2 door: a secret reference a Rewrite step puts in a header or
  the query reaches the upstream as the value, through the holder, and the
  recorded exchange shows the reference, never the exchange's token
  (`Pipelines.WireSecrets`). A reference the client wrote itself reaches
  the upstream as the text it wrote.

  async: false — the rows are written by the application's recorder buffer,
  which reaches the test's sandbox only in shared mode.
  """
  use ExUnit.Case, async: false

  import ReactiveProxy.PipelineFactory, only: [insert_pipeline: 1]
  import ReactiveProxy.TenantVarFixtures
  import ReactiveProxy.TestHelpers, only: [create_tenant: 0, checkout_proxy_repos!: 0]

  alias ReactiveProxy.H2TestClient
  alias ReactiveProxy.Pipelines
  alias ReactiveProxy.TrafficRepo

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
end
