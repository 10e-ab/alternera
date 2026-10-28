defmodule AlterneraProxy.Proxy.Streaming.H2ResponseWireSecretsTest do
  @moduledoc """
  The HTTP/2 door toward the client: a secret reference a step writes into
  a response header, a held response body or an answer reaches the client
  as the setting writes it, `{{secret.NAME}}`, never stamped with the
  exchange's token and never the value; the recorded response holds the
  same (`Pipelines.WireSecrets`).

  async: false — the rows are written by the application's recorder buffer,
  which reaches the test's sandbox only in shared mode.
  """
  use ExUnit.Case, async: false

  import AlterneraProxy.H2TestClient
  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]
  import AlterneraProxy.TenantVarFixtures

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.TrafficRepo

  @stamped ~r/secret\.TOKEN\.[A-Za-z0-9_-]{22}/

  defmodule JsonPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      conn
      |> Plug.Conn.put_resp_header("content-type", "application/json")
      |> Plug.Conn.send_resp(200, ~s({"id":1}))
    end
  end

  setup do
    AlterneraProxy.TestHelpers.checkout_proxy_repos!()

    tenant =
      AlterneraProxy.TestHelpers.create_tenant()
      |> Ash.Changeset.for_update(:update, %{body_transformations_enabled: true},
        authorize?: false
      )
      |> Ash.update!(authorize?: false)

    AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    create_variable(tenant.id, "TOKEN", "s3cr3t-value", secret: true)

    {:ok, tenant: tenant, authority: "127.0.0.1:#{start_bandit(JsonPlug)}"}
  end

  defp create_pipeline(tenant, sections) do
    insert_pipeline(
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "secrets #{System.unique_integer([:positive])}",
          host_pattern: "127.0.0.1",
          enabled: true,
          priority: 10,
          continue: true,
          conditions: []
        },
        Map.new(sections)
      )
    )

    Pipelines.Engine.clear_cache(tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)
  end

  defp step(plugin, settings), do: %{"plugin" => plugin, "settings" => settings}

  defp get(ctx) do
    conn = connect(ctx.tenant.id, auth_info: %{})
    conn = send_request(conn, 1, get_headers(ctx.authority, "/orders"))
    {_conn, status, body, headers} = read_response(conn, 1)
    {status, body, headers}
  end

  defp header(headers, name), do: Enum.find_value(headers, fn {k, v} -> if k == name, do: v end)

  defp await_row(tenant_id, attempts \\ 150) do
    result =
      TrafficRepo.query(
        """
        SELECT response_headers, response_text_body, rewritten_bodies
        FROM http_exchanges WHERE tenant_id = $1 LIMIT 1
        """,
        [Ecto.UUID.dump!(tenant_id)]
      )

    case result do
      {:ok, %{rows: [[headers, body, rewritten]]}} ->
        %{headers: headers, body: body, rewritten: rewritten}

      _ when attempts > 0 ->
        Process.sleep(20)
        await_row(tenant_id, attempts - 1)

      other ->
        flunk("no recorded exchange: #{inspect(other)}")
    end
  end

  defp refute_secret(text) do
    refute text =~ "s3cr3t", "the secret went out: #{text}"
    refute text =~ @stamped, "a token went out: #{text}"
  end

  @tag timeout: 15_000
  test "a response header and a held response body carry the reference, recorded the same",
       ctx do
    create_pipeline(ctx.tenant,
      on_send: [
        step("script", %{
          "source" => ~s|return "Bearer " .. tenant.secret("TOKEN")|,
          "target" => %{"in" => "response_headers", "name" => "X-Script"}
        }),
        step("transform", %{
          "actions" => [
            %{"action" => "json_set", "field" => "token", "value" => "{{secret.TOKEN}}"}
          ]
        })
      ]
    )

    {status, body, headers} = get(ctx)
    assert status == "200"
    assert header(headers, "x-script") == "Bearer {{secret.TOKEN}}"
    assert Jason.decode!(body) == %{"id" => 1, "token" => "{{secret.TOKEN}}"}
    refute_secret(body <> inspect(headers))

    row = await_row(ctx.tenant.id)
    refute_secret(Jason.encode!(row))
  end

  @tag timeout: 15_000
  test "an answer carries the reference", ctx do
    create_pipeline(ctx.tenant,
      on_receive: [
        step("script", %{
          "source" => ~s|return tenant.secret("TOKEN")|,
          "target" => %{"in" => "vars", "name" => "tok"}
        }),
        step("respond", %{"status" => 200, "body" => "got ${var.tok}"})
      ]
    )

    {status, body, headers} = get(ctx)
    assert status == "200"
    assert body == "got {{secret.TOKEN}}"
    refute_secret(body <> inspect(headers))
  end
end
