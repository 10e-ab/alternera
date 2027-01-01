defmodule Alternera.Proxy.Streaming.H2BodyTransformRecordingTest do
  @moduledoc """
  What the H2 codec records for an exchange a pipeline's body transformations
  rewrote: the bodies as the client and the upstream sent them in the body
  columns, and the rewritten ones in `rewritten_bodies`.

  async: false — the rows are written by the application's recorder buffer,
  which reaches the test's sandbox only in shared mode.
  """

  use ExUnit.Case, async: false

  import Alternera.H2TestClient
  import Alternera.PipelineExecutionHelpers, only: [await_exchange_row: 1]
  import Alternera.PipelineFactory, only: [insert_pipeline: 1]

  alias Alternera.Pipelines
  alias Alternera.Proxy.HeldBytesBudget
  alias Alternera.TrafficRepo

  defmodule AnswerPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      {:ok, _body, conn} = Plug.Conn.read_body(conn)

      # `x-json` asks for a JSON answer, for the body index test.
      if Plug.Conn.get_req_header(conn, "x-json") == [] do
        conn
        |> Plug.Conn.put_resp_content_type("text/plain")
        |> Plug.Conn.send_resp(200, "from upstream")
      else
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, ~s({"from":"upstream"}))
      end
    end
  end

  setup do
    Alternera.TestHelpers.checkout_proxy_repos!()

    tenant =
      Alternera.TestHelpers.create_tenant()
      |> Ash.Changeset.for_update(:update, %{body_transformations_enabled: true},
        authorize?: false
      )
      |> Ash.update!(authorize?: false)

    Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "rewrite both ways",
      host_pattern: "127.0.0.1",
      enabled: true,
      priority: 10,
      continue: true,
      conditions: [],
      # Each side's no-op regex keeps its body held: these tests are about
      # held bodies (an append or prepend alone streams, `Runner.plan_body/4`).
      request_transformations: [
        %{"type" => "body", "action" => "append", "value" => " (sent)"},
        %{"type" => "body", "action" => "regex_replace", "pattern" => "(?!)", "replacement" => ""}
      ],
      response_transformations: [
        %{"type" => "body", "action" => "prepend", "value" => "seen "},
        %{"type" => "body", "action" => "regex_replace", "pattern" => "(?!)", "replacement" => ""}
      ]
    })

    Pipelines.Engine.clear_cache(tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)

    {:ok, tenant: tenant, authority: "127.0.0.1:#{start_bandit({AnswerPlug, []})}"}
  end

  defp await_recorded_exchange(tenant_id, attempts \\ 150) do
    result =
      TrafficRepo.query(
        """
        SELECT request_text_body, response_text_body, rewritten_bodies, response_headers
        FROM http_exchanges WHERE tenant_id = $1 ORDER BY requested_at DESC LIMIT 1
        """,
        [Ecto.UUID.dump!(tenant_id)]
      )

    case result do
      {:ok, %{rows: [[request_body, response_body, rewritten, headers]]}}
      when not is_nil(rewritten) ->
        %{request: request_body, response: response_body, rewritten: rewritten, headers: headers}

      _ when attempts > 0 ->
        Process.sleep(20)
        await_recorded_exchange(tenant_id, attempts - 1)

      other ->
        flunk("no recorded exchange with rewritten bodies: #{inspect(other)}")
    end
  end

  # The setup's pipeline with Over the limit Bypass: a body it cannot hold
  # goes on untouched instead of failing its body steps.
  defp bypass_pipeline(tenant), do: update_pipeline(tenant, %{over_limit: "bypass"})

  defp update_pipeline(tenant, attrs) do
    [pipeline] =
      Pipelines.Pipeline
      |> Ash.Query.for_read(:read, %{}, tenant: tenant.id, authorize?: false)
      |> Ash.read!(tenant: tenant.id, authorize?: false)

    pipeline
    |> Ash.Changeset.for_update(:update, attrs,
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.update!(tenant: tenant.id, authorize?: false)

    Pipelines.Engine.clear_cache(tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)
  end

  test "bodies over the pipeline's limit, with bypass, are recorded as over the limit", ctx do
    [pipeline] =
      Pipelines.Pipeline
      |> Ash.Query.for_read(:read, %{}, tenant: ctx.tenant.id, authorize?: false)
      |> Ash.read!(tenant: ctx.tenant.id, authorize?: false)

    pipeline
    |> Ash.Changeset.for_update(:update, %{body_max_bytes: 10, over_limit: "bypass"},
      authorize?: false,
      tenant: ctx.tenant.id
    )
    |> Ash.update!(tenant: ctx.tenant.id, authorize?: false)

    tenant =
      ctx.tenant
      |> Ash.Changeset.for_update(:update, %{body_inspect_max_bytes: 8}, authorize?: false)
      |> Ash.update!(authorize?: false)

    Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    Pipelines.Engine.clear_cache(tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)

    sent = String.duplicate("x", 32)
    conn = connect(tenant.id, auth_info: %{})
    conn = send_request(conn, 1, post_headers(ctx.authority, "/orders"), sent)
    {_conn, "200", body, _headers} = read_response(conn, 1)

    # 13 bytes, over the 10-byte limit: sent as it came.
    assert body == "from upstream"

    assert %{
             "body" => %{
               "request" => %{"status" => "skipped", "reason" => "body over the limit"},
               "response" => %{"status" => "skipped", "reason" => "body over the limit"}
             }
           } = summary = await_execution_summary(tenant.id)

    # Both sides have body steps the bypass skipped.
    assert summary["body_index"] == %{
             "request" => %{"setting" => "auto", "built" => "skipped"},
             "response" => %{"setting" => "auto", "built" => "skipped"}
           }
  end

  # Always builds each side's index before its first body step, for a body
  # whose content type says JSON: the request's "order" is found not to be
  # JSON, the upstream's answer is.
  test "the execution records how each body was indexed", ctx do
    update_pipeline(ctx.tenant, %{request_body_index: "always", response_body_index: "always"})

    conn = connect(ctx.tenant.id, auth_info: %{})

    conn =
      send_request(conn, 1, post_headers(ctx.authority, "/orders") ++ [{"x-json", "1"}], "order")

    {_conn, "200", body, _headers} = read_response(conn, 1)

    assert body == ~s(seen {"from":"upstream"})

    assert await_execution_summary(ctx.tenant.id)["body_index"] == %{
             "request" => %{"setting" => "always", "built" => "not_json"},
             "response" => %{"setting" => "always", "built" => "json"}
           }
  end

  test "with Bypass, bodies the held-bytes budget cannot take go through, recorded as such",
       ctx do
    bypass_pipeline(ctx.tenant)
    before = HeldBytesBudget.set_limit(4)
    on_exit(fn -> HeldBytesBudget.set_limit(before) end)

    conn = connect(ctx.tenant.id, auth_info: %{})
    conn = send_request(conn, 1, post_headers(ctx.authority, "/orders"), "order body")
    {_conn, "200", body, _headers} = read_response(conn, 1)

    assert body == "from upstream"

    assert %{
             "body" => %{
               "request" => %{"status" => "skipped", "reason" => "held-bytes budget"},
               "response" => %{"status" => "skipped", "reason" => "held-bytes budget"}
             }
           } = await_execution_summary(ctx.tenant.id)
  end

  test "both bodies are recorded as sent, with the rewritten ones next to them", ctx do
    # Recording on: the client's default turns it off for the codec tests.
    conn = connect(ctx.tenant.id, auth_info: %{})
    conn = send_request(conn, 1, post_headers(ctx.authority, "/orders"), "order")
    {_conn, "200", body, _headers} = read_response(conn, 1)

    assert body == "seen from upstream"

    recorded = await_recorded_exchange(ctx.tenant.id)
    assert recorded.request == "order"
    assert recorded.response == "from upstream"

    assert %{
             "request" => %{"storage_type" => "inline_text", "text" => "order (sent)"},
             "response" => %{"text" => "seen from upstream", "size" => 18}
           } = recorded.rewritten

    # The upstream declared the length of its own body; the client got the
    # rewritten one with its length, and so does the row.
    assert recorded.headers["content-length"] == "18"
  end

  # Pipeline executions are written through the `:traffic_repo` app env,
  # which the test config points at the sandboxed `Repo`.
  defp await_execution_summary(tenant_id) do
    await_exchange_row(tenant_id)
    poll_execution_summary(tenant_id, 150)
  end

  defp poll_execution_summary(tenant_id, attempts) do
    result =
      Alternera.Repo.query(
        "SELECT summary FROM pipeline_executions WHERE tenant_id = $1 LIMIT 1",
        [Ecto.UUID.dump!(tenant_id)]
      )

    case result do
      {:ok, %{rows: [[summary]]}} ->
        summary

      _ when attempts > 0 ->
        Process.sleep(20)
        poll_execution_summary(tenant_id, attempts - 1)

      other ->
        flunk("no pipeline execution recorded: #{inspect(other)}")
    end
  end

  # A HEAD response carries no body even when the upstream ends it with an
  # empty DATA frame rather than on its head: the response body steps are
  # skipped, and the execution says why.
  test "a HEAD response's body steps are recorded as skipped", ctx do
    authority =
      start_raw_upstream(fn _request ->
        [{:headers, [{":status", "200"}, {"content-length", "5"}], false}, {:data, <<>>, true}]
      end)

    request = [
      {":method", "HEAD"},
      {":scheme", "http"},
      {":authority", authority},
      {":path", "/orders"}
    ]

    conn = send_request(connect(ctx.tenant.id, auth_info: %{}), 1, request)
    {_conn, "200", body, headers} = read_response(conn, 1)

    assert body == ""
    assert {"content-length", "5"} in headers

    assert %{
             "body" => %{
               "response" => %{"status" => "skipped", "reason" => "response has no body"}
             }
           } =
             await_execution_summary(ctx.tenant.id)
  end
end
