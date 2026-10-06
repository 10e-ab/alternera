defmodule ReactiveProxy.Proxy.Streaming.H2MapScriptBodyTest do
  @moduledoc """
  The Map and Script plugins through the H2 codec, on both sides: a
  request body is mapped before it goes upstream and a response body
  before it is returned, and the exchange records the bodies as the client
  and the upstream sent them, with the rewritten ones next to them.

  async: false — the rows are written by the application's recorder buffer,
  which reaches the test's sandbox only in shared mode.
  """

  use ExUnit.Case, async: false

  import ReactiveProxy.H2TestClient
  import ReactiveProxy.PipelineFactory, only: [insert_pipeline: 1]

  alias ReactiveProxy.ItemMappingFixture
  alias ReactiveProxy.Pipelines
  alias ReactiveProxy.TrafficRepo

  # Records the body it got and answers with the JSON the test put in the
  # request's `x-answer` header, or with the item-mapping fixture of as many
  # items as `x-fixture` says (too large for a header).
  defmodule JsonPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, opts) do
      {:ok, body, conn} = Plug.Conn.read_body(conn, length: 5_000_000)
      send(Keyword.fetch!(opts, :parent), {:upstream_body, body})

      answer =
        case {Plug.Conn.get_req_header(conn, "x-answer"),
              Plug.Conn.get_req_header(conn, "x-fixture")} do
          {[encoded], _fixture} -> Base.decode64!(encoded)
          {[], [items]} -> ReactiveProxy.ItemMappingFixture.input(String.to_integer(items))
          {[], []} -> ~s({"ok":true})
        end

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, answer)
    end
  end

  setup do
    ReactiveProxy.TestHelpers.checkout_proxy_repos!()

    tenant =
      ReactiveProxy.TestHelpers.create_tenant()
      |> Ash.Changeset.for_update(:update, %{body_transformations_enabled: true},
        authorize?: false
      )
      |> Ash.update!(authorize?: false)

    ReactiveProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    {:ok, tenant: tenant, authority: "127.0.0.1:#{start_bandit({JsonPlug, parent: self()})}"}
  end

  defp create_pipeline(tenant, steps) do
    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "map and script #{System.unique_integer([:positive])}",
      host_pattern: "127.0.0.1",
      enabled: true,
      priority: 10,
      continue: true,
      conditions: [],
      steps: steps
    })

    Pipelines.Engine.clear_cache(tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)
  end

  defp map_step(direction, settings),
    do: %{"plugin" => "map", "settings" => Map.put(settings, "direction", direction)}

  defp script_step(direction, source),
    do: %{
      "plugin" => "script",
      "settings" => %{"direction" => direction, "language" => "lua", "source" => source}
    }

  defp post(ctx, body, answer, opts \\ []) do
    conn = connect(ctx.tenant.id, opts)

    answer_header =
      case answer do
        {:fixture, items} -> {"x-fixture", Integer.to_string(items)}
        json -> {"x-answer", Base.encode64(json)}
      end

    headers = post_headers(ctx.authority, "/orders") ++ [answer_header]
    conn = send_request(conn, 1, headers, body)
    {_conn, status, response_body, _headers} = read_response(conn, 1)
    assert status == "200"
    response_body
  end

  defp upstream_body do
    assert_receive {:upstream_body, body}, 3_000
    body
  end

  defp await_recorded_exchange(tenant_id, attempts \\ 150) do
    result =
      TrafficRepo.query(
        """
        SELECT request_text_body, response_text_body, rewritten_bodies
        FROM http_exchanges WHERE tenant_id = $1 ORDER BY requested_at DESC LIMIT 1
        """,
        [Ecto.UUID.dump!(tenant_id)]
      )

    case result do
      {:ok, %{rows: [[request_body, response_body, rewritten]]}} when not is_nil(rewritten) ->
        %{request: request_body, response: response_body, rewritten: rewritten}

      _ when attempts > 0 ->
        Process.sleep(20)
        await_recorded_exchange(tenant_id, attempts - 1)

      other ->
        flunk("no recorded exchange with rewritten bodies: #{inspect(other)}")
    end
  end

  test "Map on the request, Script on the response, both recorded", ctx do
    create_pipeline(ctx.tenant, [
      map_step("request", %{"fields" => [%{"to" => "id", "from" => "Order.Id"}]}),
      script_step("response", "return obj('status', payload.state, 'echo', payload.id)")
    ])

    # Recording on: the client's default turns it off for the codec tests.
    body = post(ctx, ~s({"Order": {"Id": 5}}), ~s({"id": 5, "state": "open"}), auth_info: %{})

    assert upstream_body() == ~s({"id":5})
    assert body == ~s({"status":"open","echo":5})

    recorded = await_recorded_exchange(ctx.tenant.id)
    assert recorded.request == ~s({"Order": {"Id": 5}})
    assert recorded.response == ~s({"id": 5, "state": "open"})

    assert %{
             "request" => %{"text" => ~s({"id":5})},
             "response" => %{"text" => ~s({"status":"open","echo":5})}
           } = recorded.rewritten
  end

  test "Script on the request", ctx do
    create_pipeline(ctx.tenant, [
      script_step("request", "payload.added = arr() return payload")
    ])

    assert post(ctx, ~s({"z": 1, "a": {}}), ~s({"ok":true})) == ~s({"ok":true})
    assert upstream_body() == ~s({"z":1,"a":{},"added":[]})
  end

  test "Map on the response: the item mapping", ctx do
    create_pipeline(ctx.tenant, [map_step("response", ItemMappingFixture.map_settings())])

    body = post(ctx, "{}", {:fixture, 40})
    assert Jason.decode!(body, objects: :ordered_objects) == ItemMappingFixture.expected(40)
  end
end
