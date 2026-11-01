defmodule AlterneraProxy.Proxy.Streaming.H2MapScriptBodyTest do
  @moduledoc """
  The Map and Script plugins through the H2 codec, on both sides: a
  request body is mapped before it goes upstream and a response body
  before it is returned, and the exchange records the bodies as the client
  and the upstream sent them, with the rewritten ones next to them.

  async: false — the rows are written by the application's recorder buffer,
  which reaches the test's sandbox only in shared mode.
  """

  use ExUnit.Case, async: false

  import AlterneraProxy.H2TestClient
  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]

  alias AlterneraProxy.ItemMappingFixture
  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.TrafficRepo

  # Records the body it got and answers with the JSON the test put in the
  # request's `x-answer` header, or with the item-mapping fixture of as many
  # items as `x-fixture` says (too large for a header), as
  # `application/json` or as the type `x-type` names.
  defmodule JsonPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, opts) do
      {:ok, body, conn} = Plug.Conn.read_body(conn, length: 5_000_000)
      send(Keyword.fetch!(opts, :parent), {:upstream_body, body})

      send(
        Keyword.fetch!(opts, :parent),
        {:upstream_content_type, Plug.Conn.get_req_header(conn, "content-type")}
      )

      answer =
        case {Plug.Conn.get_req_header(conn, "x-answer"),
              Plug.Conn.get_req_header(conn, "x-fixture")} do
          {[encoded], _fixture} -> Base.decode64!(encoded)
          {[], [items]} -> AlterneraProxy.ItemMappingFixture.input(String.to_integer(items))
          {[], []} -> ~s({"ok":true})
        end

      type =
        case Plug.Conn.get_req_header(conn, "x-type") do
          [type] -> type
          [] -> "application/json"
        end

      conn
      |> Plug.Conn.put_resp_header("content-type", type)
      |> Plug.Conn.send_resp(200, answer)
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

    {:ok, tenant: tenant, authority: "127.0.0.1:#{start_bandit({JsonPlug, parent: self()})}"}
  end

  # `steps`: `{section, node}` pairs (`map_step/2`, `script_step/2`), in
  # order; each node goes into its section.
  defp create_pipeline(tenant, steps) do
    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "map and script #{System.unique_integer([:positive])}",
      host_pattern: "127.0.0.1",
      enabled: true,
      priority: 10,
      continue: true,
      conditions: [],
      on_receive: for({:on_receive, node} <- steps, do: node),
      on_send: for({:on_send, node} <- steps, do: node)
    })

    Pipelines.Engine.clear_cache(tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)
  end

  defp section("request"), do: :on_receive
  defp section("response"), do: :on_send

  defp map_step(direction, settings),
    do: {section(direction), %{"plugin" => "map", "settings" => settings}}

  # The snippets read the body as `body` and its type as `content_type`,
  # locals the first line binds from the step's side (`req` or `res`), as
  # the migration of stored scripts does.
  defp script_step(direction, source) do
    side = if direction == "request", do: "req", else: "res"

    {section(direction),
     %{
       "plugin" => "script",
       "settings" => %{
         "language" => "lua",
         "source" => "local body, content_type = #{side}.body, #{side}.content_type\n" <> source
       }
     }}
  end

  defp post(ctx, body, answer, opts \\ []) do
    {response_body, _headers} = post_with_headers(ctx, body, answer, opts)
    response_body
  end

  # `opts`: `:auth_info` for the connection, `:headers` to add to the
  # request (a header already there is replaced).
  defp post_with_headers(ctx, body, answer, opts) do
    {extra, opts} = Keyword.pop(opts, :headers, [])
    conn = connect(ctx.tenant.id, opts)

    answer_header =
      case answer do
        {:fixture, items} -> {"x-fixture", Integer.to_string(items)}
        json -> {"x-answer", Base.encode64(json)}
      end

    names = Enum.map(extra, &elem(&1, 0))

    headers =
      Enum.reject(post_headers(ctx.authority, "/orders"), &(elem(&1, 0) in names)) ++
        extra ++ [answer_header]

    conn = send_request(conn, 1, headers, body)
    {_conn, status, response_body, response_headers} = read_response(conn, 1)
    assert status == "200"
    {response_body, response_headers}
  end

  defp header(headers, name), do: Enum.find_value(headers, fn {k, v} -> if k == name, do: v end)

  defp upstream_body do
    assert_receive {:upstream_body, body}, 3_000
    body
  end

  defp await_recorded_exchange(tenant_id, attempts \\ 150) do
    result =
      TrafficRepo.query(
        """
        SELECT request_text_body, response_text_body, rewritten_bodies, request_headers,
               original_request, response_headers, original_response
        FROM http_exchanges WHERE tenant_id = $1 ORDER BY requested_at DESC LIMIT 1
        """,
        [Ecto.UUID.dump!(tenant_id)]
      )

    case result do
      {:ok,
       %{
         rows: [
           [
             request_body,
             response_body,
             rewritten,
             request_headers,
             original_request,
             response_headers,
             original_response
           ]
         ]
       }}
      when not is_nil(rewritten) ->
        %{
          request: request_body,
          response: response_body,
          rewritten: rewritten,
          request_headers: request_headers,
          original_request: original_request,
          response_headers: response_headers,
          original_response: original_response
        }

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
      script_step(
        "response",
        "local payload = json.decode(body)\n" <>
          "return json.encode(obj('status', payload.state, 'echo', payload.id))"
      )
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
      script_step(
        "request",
        "local payload = json.decode(body) payload.added = arr() return json.encode(payload)"
      )
    ])

    assert post(ctx, ~s({"z": 1, "a": {}}), ~s({"ok":true})) == ~s({"ok":true})
    assert upstream_body() == ~s({"z":1,"a":{},"added":[]})
  end

  test "Script on a text request body: the bytes it returns, its content type", ctx do
    create_pipeline(ctx.tenant, [
      script_step("request", "return string.upper(body) .. '|' .. content_type")
    ])

    post(ctx, "hello", ~s({"ok":true}), headers: [{"content-type", "text/plain"}])
    assert upstream_body() == "HELLO|text/plain"
  end

  test "Script on a text response: new content-length, content-type kept", ctx do
    create_pipeline(ctx.tenant, [
      script_step(
        "response",
        "if payload then return 'payload is defined' end return body .. '!'"
      )
    ])

    {body, headers} =
      post_with_headers(ctx, "{}", "plain text",
        headers: [{"x-type", "text/plain; charset=utf-8"}]
      )

    assert body == "plain text!"
    assert header(headers, "content-type") == "text/plain; charset=utf-8"
    assert header(headers, "content-length") == "#{byte_size(body)}"
  end

  defp content_type_of(headers) do
    Enum.find_value(headers, fn {k, v} ->
      if String.downcase(k) == "content-type", do: v
    end)
  end

  test "a Script's second value replaces the request's content-type upstream", ctx do
    create_pipeline(ctx.tenant, [
      script_step("request", ~s|return json.encode(obj("text", body)), "application/json"|)
    ])

    post(ctx, "hello", ~s({"ok":true}),
      headers: [{"content-type", "text/plain"}],
      auth_info: %{}
    )

    assert upstream_body() == ~s({"text":"hello"})
    assert_receive {:upstream_content_type, ["application/json"]}, 3_000

    recorded = await_recorded_exchange(ctx.tenant.id)
    assert content_type_of(recorded.request_headers) == "application/json"
    assert %{"headers" => original} = recorded.original_request
    assert content_type_of(original) == "text/plain"
  end

  test "a rewritten body keeps the head the client sent", ctx do
    create_pipeline(ctx.tenant, [script_step("request", ~s|return body .. " and more"|)])

    post(ctx, "hello", ~s({"ok":true}),
      headers: [{"content-type", "text/plain"}],
      auth_info: %{}
    )

    assert upstream_body() == "hello and more"

    recorded = await_recorded_exchange(ctx.tenant.id)
    assert %{"headers" => original} = recorded.original_request
    assert content_type_of(original) == "text/plain"
  end

  test "a Script's second value replaces the response's content-type", ctx do
    create_pipeline(ctx.tenant, [
      script_step("response", ~s|return string.upper(body), "text/x-shout"|)
    ])

    {body, headers} =
      post_with_headers(ctx, "{}", "quiet", headers: [{"x-type", "text/plain"}], auth_info: %{})

    assert body == "QUIET"
    assert content_type_of(headers) == "text/x-shout"
    assert Enum.count(headers, fn {k, _v} -> k == "content-type" end) == 1
    assert content_type_of(headers) != nil
    assert List.keyfind(headers, "content-length", 0) == {"content-length", "5"}

    recorded = await_recorded_exchange(ctx.tenant.id)
    assert content_type_of(recorded.response_headers) == "text/x-shout"
    assert %{"headers" => original} = recorded.original_response
    assert content_type_of(original) == "text/plain"
    assert %{"response" => %{"content_type" => "text/x-shout"}} = recorded.rewritten
  end

  test "Map on the response: the item mapping", ctx do
    settings = Map.delete(ItemMappingFixture.map_settings(), "direction")
    create_pipeline(ctx.tenant, [map_step("response", settings)])

    body = post(ctx, "{}", {:fixture, 40})
    assert Jason.decode!(body, objects: :ordered_objects) == ItemMappingFixture.expected(40)
  end
end
