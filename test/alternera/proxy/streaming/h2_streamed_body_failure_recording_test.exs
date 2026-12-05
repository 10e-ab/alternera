defmodule Alternera.Proxy.Streaming.H2StreamedBodyFailureRecordingTest do
  @moduledoc """
  What the H2 codec records when a streamed body step cannot go on after
  part of the body went out (`Pipelines.Runner.stream_failed/2`,
  `BodyRewrite.record_stream_failure/4`): the step failed on the
  execution, with its error type and `summary.error`, and a termination
  that blames the side at fault. A step that failed on its own account (a
  Script's `each` that raised) is the pipeline's, `proxy_error` /
  `pipeline_failed`; bytes it could not read (`malformed_body`) are the
  sender's, as before. A request body the step cannot read is answered
  400 while no response head went out; every other failure resets the
  stream.

  async: false — the rows are written by the application's recorder buffer,
  which reaches the test's sandbox only in shared mode.
  """

  use ExUnit.Case, async: false

  import Alternera.H2TestClient

  import Alternera.PipelineExecutionHelpers,
    only: [await_body_outcome: 2, await_termination: 1]

  import Alternera.PipelineFactory, only: [insert_pipeline: 1]

  alias Alternera.Pipelines

  # Reads the request body, then answers with the body the test put in the
  # request's `x-answer` header, sent in 4-byte chunks so the response
  # streams through the steps a piece at a time.
  defmodule AnswerPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      {:ok, _body, conn} = Plug.Conn.read_body(conn)

      case Plug.Conn.get_req_header(conn, "x-answer") do
        [body] ->
          conn =
            conn
            |> Plug.Conn.put_resp_content_type("application/json")
            |> Plug.Conn.send_chunked(200)

          send_in_chunks(conn, body)

        [] ->
          Plug.Conn.send_resp(conn, 200, "upstream")
      end
    end

    defp send_in_chunks(conn, <<piece::binary-size(4), rest::binary>>) do
      {:ok, conn} = Plug.Conn.chunk(conn, piece)
      send_in_chunks(conn, rest)
    end

    defp send_in_chunks(conn, last) do
      {:ok, conn} = Plug.Conn.chunk(conn, last)
      conn
    end
  end

  @fails_on_2 ~s|function each(r) if r.Id == 2 then error("record 2") end return r end|

  setup do
    Alternera.TestHelpers.checkout_proxy_repos!()

    tenant =
      Alternera.TestHelpers.create_tenant()
      |> Ash.Changeset.for_update(:update, %{body_transformations_enabled: true},
        authorize?: false
      )
      |> Ash.update!(authorize?: false)

    Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    {:ok, tenant: tenant, authority: "127.0.0.1:#{start_bandit({AnswerPlug, []})}"}
  end

  defp create_pipeline(tenant, step) do
    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "streamed #{System.unique_integer([:positive])}",
      host_pattern: "127.0.0.1",
      enabled: true,
      priority: 10,
      conditions: [],
      steps: [step]
    })

    Pipelines.Engine.clear_cache(tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)
  end

  defp script(direction, source) do
    %{
      "plugin" => "script",
      "settings" => %{"direction" => direction, "language" => "lua", "source" => source}
    }
  end

  defp map(direction) do
    %{
      "plugin" => "map",
      "settings" => %{
        "direction" => direction,
        "each" => "",
        "fields" => [%{"to" => "id", "from" => "Id"}]
      }
    }
  end

  defp reset?(conn, sid) do
    case recv_content_frame(conn) do
      {{:rst_stream, ^sid, _code}, _conn} -> true
      {{:data, ^sid, true, _payload, _}, _conn} -> false
      {{:headers, ^sid, true, _, _}, _conn} -> false
      {_frame, conn} -> reset?(conn, sid)
    end
  end

  defp get(ctx, answer) do
    conn = connect(ctx.tenant.id, auth_info: %{})
    send_request(conn, 1, get_headers(ctx.authority, "/orders") ++ [{"x-answer", answer}])
  end

  defp post(ctx, body) do
    conn = connect(ctx.tenant.id, auth_info: %{})
    send_request(conn, 1, post_headers(ctx.authority, "/orders"), body)
  end

  describe "a streamed response" do
    test "a record script error mid-body: the step failed, the pipeline blamed", ctx do
      create_pipeline(ctx.tenant, script("response", @fails_on_2))
      assert reset?(get(ctx, ~s([{"Id":1},{"Id":2},{"Id":3}])), 1)

      {outcome, summary, success} = await_body_outcome(ctx.tenant.id, :response)
      refute success
      assert %{"status" => "failed"} = outcome

      assert [%{"outcome" => "failed", "error_type" => "script_error", "error" => error}] =
               summary["steps"]

      assert error =~ "record 2"
      assert %{"type" => "script_error", "message" => message} = summary["error"]
      assert message =~ "record 2"

      assert %{
               termination: "proxy_error",
               termination_reason: "pipeline_failed",
               termination_phase: "response_body"
             } = await_termination(ctx.tenant.id)
    end

    test "an array that breaks off: the step failed, the upstream blamed", ctx do
      create_pipeline(ctx.tenant, map("response"))
      assert reset?(get(ctx, ~s([{"Id":1},{"Id" 2}])), 1)

      {outcome, summary, success} = await_body_outcome(ctx.tenant.id, :response)
      refute success
      assert %{"status" => "failed"} = outcome
      assert [%{"outcome" => "failed", "error_type" => "malformed_body"}] = summary["steps"]

      assert %{
               termination: "upstream_aborted",
               termination_reason: "upstream_protocol_error",
               termination_phase: "response_body"
             } = await_termination(ctx.tenant.id)
    end
  end

  describe "a streamed request" do
    test "a record script error mid-body: the step failed, the pipeline blamed", ctx do
      create_pipeline(ctx.tenant, script("request", @fails_on_2))
      assert reset?(post(ctx, ~s([{"Id":1},{"Id":2},{"Id":3}])), 1)

      {outcome, summary, success} = await_body_outcome(ctx.tenant.id, :request)
      refute success
      assert %{"status" => "failed"} = outcome

      # The step's entry from the request head gains its body phase's outcome.
      assert [%{"request_body" => %{"outcome" => "failed", "error_type" => "script_error"}}] =
               summary["steps"]

      assert %{"type" => "script_error"} = summary["error"]

      assert %{termination: "proxy_error", termination_reason: "pipeline_failed"} =
               await_termination(ctx.tenant.id)
    end

    test "an array that breaks off: answered 400, the step failed, the client blamed", ctx do
      create_pipeline(ctx.tenant, map("request"))

      # No response head went out yet: the client is answered 400, as the
      # H1 door answers it, not reset.
      {_conn, status, body, _headers} = read_response(post(ctx, ~s([{"Id":1},{"Id" 2}])), 1)
      assert status == "400"
      assert body =~ "a pipeline step could not read the request body"

      {outcome, summary, success} = await_body_outcome(ctx.tenant.id, :request)
      refute success
      assert %{"status" => "failed"} = outcome

      assert [%{"request_body" => %{"outcome" => "failed", "error_type" => "malformed_body"}}] =
               summary["steps"]

      assert %{termination: "proxy_refused", termination_reason: "request_framing"} =
               await_termination(ctx.tenant.id)
    end
  end
end
