defmodule AlterneraProxy.Proxy.Streaming.H2AnswerHeadLengthTest do
  @moduledoc """
  A head the H2 door builds itself, for a mock or for a pipeline's answer
  in place of the upstream's response, carries the body's `content-length`
  (`H2HolderCodec`'s `answer_length/2`), none on a status without content,
  and never a `Connection`; the row records the list sent.
  async: false — the rows are written by the application's recorder
  buffers, which reach the test's sandbox only in shared mode.
  """
  use ExUnit.Case, async: false

  import AlterneraProxy.H2TestClient
  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Testing.Test
  alias AlterneraProxy.Testing.TestMatcher
  alias AlterneraProxy.TrafficRepo

  defmodule AnswerPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      {:ok, _body, conn} = Plug.Conn.read_body(conn)

      conn
      |> Plug.Conn.put_resp_content_type("text/plain")
      |> Plug.Conn.send_resp(200, "from upstream")
    end
  end

  setup do
    AlterneraProxy.TestHelpers.checkout_proxy_repos!()
    tenant = AlterneraProxy.TestHelpers.create_tenant()
    {:ok, tenant: tenant, authority: "127.0.0.1:#{start_bandit({AnswerPlug, []})}"}
  end

  defp create_mock(tenant, path, status, body) do
    {:ok, mock} =
      Test
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "GET #{path}",
        type: :mock,
        enabled: true,
        priority: 100,
        conditions: %{
          "1" => %{"type" => "path", "pattern" => path, "operator" => "equals", "enabled" => true}
        },
        status_code: status,
        response_text_body: body,
        response_headers: %{"content-type" => "text/plain"}
      })
      |> Ash.create(authorize?: false, tenant: tenant.id)

    :ok = TestMatcher.invalidate_test_list_cache(tenant.id)
    :ok = TestMatcher.invalidate_host_no_match_cache(tenant.id)
    mock
  end

  defp respond_on_send(tenant, status, body) do
    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "answers on send",
      host_pattern: "127.0.0.1",
      enabled: true,
      priority: 10,
      on_send: [
        %{
          "plugin" => "respond",
          "settings" => %{"status" => status, "body" => body, "content_type" => "text/plain"}
        }
      ]
    })

    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)
  end

  # Recording on: the client's default turns it off for the codec tests.
  defp request(tenant, headers) do
    conn = connect(tenant.id, auth_info: %{})
    conn = send_request(conn, 1, headers)
    {_conn, status, body, decoded} = read_response(conn, 1)
    {status, body, decoded}
  end

  defp await_recorded_headers(tenant_id, attempts \\ 150) do
    case TrafficRepo.query(
           "SELECT response_headers FROM http_exchanges WHERE tenant_id = $1 " <>
             "ORDER BY requested_at DESC LIMIT 1",
           [Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: [[headers]]}} when is_map(headers) ->
        headers

      _ when attempts > 0 ->
        Process.sleep(20)
        await_recorded_headers(tenant_id, attempts - 1)

      other ->
        flunk("no recorded exchange: #{inspect(other)}")
    end
  end

  test "a mock's head carries its body's length, and the row records it", ctx do
    create_mock(ctx.tenant, "/mocked", 200, "from mock")

    assert {"200", "from mock", headers} =
             request(ctx.tenant, get_headers(ctx.authority, "/mocked"))

    assert {"content-length", "9"} in headers
    refute Enum.any?(headers, fn {k, _v} -> k == "connection" end)

    recorded = await_recorded_headers(ctx.tenant.id)
    assert recorded["content-length"] == "9"
    assert recorded["content-type"] == "text/plain"
    refute Map.has_key?(recorded, "connection")
  end

  test "an answer in place of the upstream's response carries its own length", ctx do
    respond_on_send(ctx.tenant, 418, "teapot")

    assert {"418", "teapot", headers} = request(ctx.tenant, get_headers(ctx.authority, "/up"))
    assert {"content-length", "6"} in headers

    recorded = await_recorded_headers(ctx.tenant.id)
    assert recorded["content-length"] == "6"
  end

  test "a status without content carries no length", ctx do
    create_mock(ctx.tenant, "/empty", 204, "")

    assert {"204", "", headers} = request(ctx.tenant, get_headers(ctx.authority, "/empty"))
    refute Enum.any?(headers, fn {k, _v} -> k == "content-length" end)

    recorded = await_recorded_headers(ctx.tenant.id)
    refute Map.has_key?(recorded, "content-length")
  end
end
