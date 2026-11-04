defmodule AlterneraProxy.Proxy.Streaming.H2PendingDecisionTest do
  @moduledoc """
  The HTTP/2 codec runs a stream's request-phase pipeline decision in a
  task of its own and keeps serving the connection's other streams while
  it waits (`H2HolderCodec.start_decision/5`): a stream whose pipeline
  sleeps does not hold the next stream behind it. DATA the client sends
  meanwhile is queued and reaches the upstream once the decision lands; a
  client reset while the decision is pending is honoured and the late
  outcome ignored; a decision past its wall-clock bound is stopped and the
  stream answered 502, the connection living on; a step past its own
  timeout is stopped with the task (`Pipelines.StepWatchdog`) and the
  stream answered 502 at once, naming the step.

  The response side runs the same way (`H2HolderCodec.start_phase/7`): a
  stream whose response head or response body steps sleep does not hold
  the next stream, what the upstream sends meanwhile follows the head
  whole, and a client reset while they run is honoured. So do the request
  side's phases before the upstream is dialled: the rules again on a held
  body, the rules on a body that cannot be held (in the decision's task), a
  held body's steps and On error for a dial that failed; and the response
  steps on a mock's answer.

  async: false — the rows are written by the application's recorder
  buffers, which reach the test's sandbox only in shared mode.
  """
  use ExUnit.Case, async: false

  import AlterneraProxy.H2TestClient
  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Proxy.HeldBytesBudget
  alias AlterneraProxy.Proxy.Streaming.H2HpackCodecPair
  alias AlterneraProxy.Testing.{Test, TestMatcher}

  @sleep_ms 400

  defmodule Sleeper do
    use AlterneraProxy.Plugin,
      id: "h2_pending_sleeper",
      name: "Sleeper",
      description: "Sleeps in the request phase.",
      feature: nil

    def init(settings), do: {:ok, settings}
    def requirements(%{"side" => "response"}), do: [:response]
    def requirements(%{"side" => "response_body"}), do: [:response_body]
    def requirements(%{"side" => "request_body"}), do: [:request_body]
    def requirements(_opts), do: [:request]

    def request(request, _opts, _context) do
      Process.sleep(400)
      {:cont, request}
    end

    def request_body(body, _opts, _context) do
      Process.sleep(400)
      {:ok, body, %{}}
    end

    def response(response, _opts, _context) do
      Process.sleep(400)
      {:cont, response}
    end

    def response_body(body, _opts, _context) do
      Process.sleep(400)
      {:ok, body, %{}}
    end

    def editor, do: __MODULE__
    def describe(_settings), do: "sleeper"
  end

  defmodule EchoPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      conn
      |> Plug.Conn.put_resp_content_type("text/plain")
      |> Plug.Conn.send_resp(200, "echo:" <> body)
    end
  end

  setup do
    AlterneraProxy.TestHelpers.checkout_proxy_repos!()
    tenant = AlterneraProxy.TestHelpers.create_tenant()
    pipeline = slow_pipeline(tenant)

    {:ok,
     tenant: tenant, pipeline: pipeline, authority: "127.0.0.1:#{start_bandit({EchoPlug, []})}"}
  end

  # The kill a served exchange reports for the Metrics tab
  # (`[:alternera_proxy, :pipelines, :step, :killed]`), this test's tenant's
  # alone, as `{:step_killed, metadata}`.
  defp watch_kills(tenant_id) do
    id = {__MODULE__, make_ref()}

    :telemetry.attach(
      id,
      [:alternera_proxy, :pipelines, :step, :killed],
      &__MODULE__.forward_kill/4,
      {self(), tenant_id}
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  @doc false
  def forward_kill(_event, _measurements, %{tenant_id: tenant_id} = meta, {pid, tenant_id}),
    do: send(pid, {:step_killed, meta})

  def forward_kill(_event, _measurements, _meta, _config), do: :ok

  @path_slow %{"type" => "path", "operator" => "equals", "pattern" => "/slow"}

  # A stored pipeline matching `/slow` (or `conditions`) whose cached
  # request side ends with `Sleeper`. The plugin registry is a compile-time
  # list, so a stored step cannot name a test plugin; the engine's cache
  # entry is rewritten with the prepared step `Runner.prepare_with/6` makes
  # for a registered one. Every pipeline the tenant has gets one.
  defp slow_pipeline(tenant, conditions \\ [@path_slow]) do
    pipeline =
      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "slow",
        host_pattern: "127.0.0.1",
        enabled: true,
        priority: 10,
        continue: true,
        conditions: conditions,
        request_transformations: [%{"type" => "headers", "add" => %{"x-slow" => "yes"}}]
      })

    warm_cache(tenant)
    put_sleeper(tenant, pipeline, policy: :continue)
  end

  defp warm_cache(tenant) do
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)
    _ = Pipelines.Engine.get_stats()
    :ets.delete(:pipelines_cache, {tenant.id, :pipelines})

    {:ok, _request, _applied} =
      Pipelines.Engine.apply_pipelines(
        %{
          method: "GET",
          host: "127.0.0.1",
          path: "/slow",
          url: "http://127.0.0.1/slow",
          headers: %{},
          tenant_id: tenant.id
        },
        tenant.id
      )
  end

  # A tenant whose pipelines may read a request's body for their conditions.
  defp body_matching_tenant do
    tenant =
      AlterneraProxy.TestHelpers.create_tenant()
      |> Ash.Changeset.for_update(
        :update,
        %{body_matching_enabled: true, body_match_max_bytes: 1_024},
        authorize?: false
      )
      |> Ash.update!(authorize?: false)

    AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    tenant
  end

  @body_held %{"type" => "request_body", "operator" => "contains", "value" => "held"}

  # The cached pipeline's request side, or its response side (`side:
  # :response`, or `:response_body` for a step on the response body,
  # `:request_body` for one on the request body), with `Sleeper` as its
  # last step, with `step_opts` (`Runner.prepare_with/6`); a sleeper put
  # before is replaced.
  defp put_sleeper(tenant, pipeline, step_opts) do
    {phase, step_opts} = Keyword.pop(step_opts, :side, :request)

    side =
      case phase do
        :response_body -> :response
        :request_body -> :request
        phase -> phase
      end

    cached = Pipelines.Engine.cached_pipelines(tenant.id)
    assert is_list(cached)
    identity = %{tenant_id: tenant.id, pipeline_id: pipeline.id, pipeline_name: "slow"}
    settings = if phase == :request, do: %{}, else: %{"side" => Atom.to_string(phase)}

    without = fn steps -> Enum.reject(steps, &(Map.get(&1, :id) == "sleeper")) end

    cached =
      Enum.map(cached, fn %{flow: flow} = entry ->
        flow = %{flow | request: without.(flow.request), response: without.(flow.response)}
        steps = Map.get(flow, side)
        path = "flow/#{length(steps)}"
        sleeper = Runner.prepare_with(Sleeper, settings, path, identity, "sleeper", step_opts)
        %{entry | flow: Map.put(flow, side, steps ++ [sleeper])}
      end)

    :ets.insert(:pipelines_cache, {{tenant.id, :pipelines}, cached})
    pipeline
  end

  test "a stream whose decision waits does not hold the next stream", ctx do
    conn = connect(ctx.tenant.id)
    conn = send_request(conn, 1, get_headers(ctx.authority, "/slow"))
    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))

    # Stream 3's response is the first content frame: stream 1 is still
    # deciding. Then stream 1's arrives.
    {conn, "200", "echo:", _headers} = read_response(conn, 3)
    {_conn, "200", "echo:", _headers} = read_response(conn, 1)
  end

  test "DATA sent while the decision is pending reaches the upstream", ctx do
    conn = connect(ctx.tenant.id)
    body = String.duplicate("payload ", 1_000)
    conn = send_request(conn, 1, post_headers(ctx.authority, "/slow"), body)

    {_conn, "200", echoed, _headers} = read_response(conn, 1)
    assert echoed == "echo:" <> body
  end

  test "a client reset while the decision is pending is honoured", ctx do
    conn = connect(ctx.tenant.id)
    conn = send_request(conn, 1, get_headers(ctx.authority, "/slow"))
    # RST_STREAM(CANCEL) on stream 1 while its decision sleeps.
    :ok = :gen_tcp.send(conn.sock, encode_frame(0x3, 0, 1, <<0x8::32>>))

    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))
    {conn, "200", "echo:", _headers} = read_response(conn, 3)

    # The late outcome is ignored and the connection serves on.
    Process.sleep(@sleep_ms + 100)
    conn = send_request(conn, 5, get_headers(ctx.authority, "/fast"))
    {_conn, "200", "echo:", _headers} = read_response(conn, 5)
  end

  test "a step past its timeout is stopped with its task and the stream answered", ctx do
    # The step sleeps 400 ms under a 50 ms timeout, with a policy of
    # `continue` that cannot apply: the decision's process is killed and
    # the stream answered as a pipeline failure, without the whole sleep.
    watch_kills(ctx.tenant.id)
    put_sleeper(ctx.tenant, ctx.pipeline, policy: :continue, timeout_ms: 50)
    conn = connect(ctx.tenant.id)
    started = System.monotonic_time(:millisecond)
    conn = send_request(conn, 1, get_headers(ctx.authority, "/slow"))
    {conn, "502", _body, _headers} = read_response(conn, 1)
    assert System.monotonic_time(:millisecond) - started < @sleep_ms
    pipeline_id = ctx.pipeline.id

    assert_receive {:step_killed,
                    %{step_id: "sleeper", phase: :request, pipeline_id: ^pipeline_id}}

    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))
    {_conn, "200", "echo:", _headers} = read_response(conn, 3)
  end

  # A mock answering `/slow` with "stored", after `delay_ms`.
  defp slow_mock(tenant, delay_ms) do
    Test
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      name: "delayed",
      type: :mock,
      enabled: true,
      priority: 100,
      conditions: %{
        "1" => %{
          "type" => "path",
          "pattern" => "/slow",
          "operator" => "equals",
          "enabled" => true
        }
      },
      status_code: 200,
      response_text_body: "stored",
      response_delay_ms: delay_ms
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)

    :ok = TestMatcher.invalidate_test_list_cache(tenant.id)
    :ok = TestMatcher.invalidate_host_no_match_cache(tenant.id)
  end

  test "what queued behind the decision queues on behind a mock that waits", ctx do
    slow_mock(ctx.tenant, 100)
    conn = connect(ctx.tenant.id)
    body = String.duplicate("payload ", 1_000)
    conn = send_request(conn, 1, post_headers(ctx.authority, "/slow"), body)
    {conn, "200", "stored", _headers} = read_response(conn, 1)

    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))
    {_conn, "200", "echo:", _headers} = read_response(conn, 3)
  end

  test "a response step past its timeout is stopped and the response replaced", ctx do
    watch_kills(ctx.tenant.id)
    put_sleeper(ctx.tenant, ctx.pipeline, side: :response, policy: :continue, timeout_ms: 50)
    conn = connect(ctx.tenant.id)
    started = System.monotonic_time(:millisecond)
    conn = send_request(conn, 1, get_headers(ctx.authority, "/slow"))
    {conn, "502", _body, _headers} = read_response(conn, 1)
    assert System.monotonic_time(:millisecond) - started < @sleep_ms
    assert_receive {:step_killed, %{step_id: "sleeper", phase: :response}}

    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))
    {_conn, "200", "echo:", _headers} = read_response(conn, 3)
  end

  test "a response step that keeps its time runs in its task", ctx do
    put_sleeper(ctx.tenant, ctx.pipeline, side: :response, policy: :continue)
    conn = connect(ctx.tenant.id)
    conn = send_request(conn, 1, get_headers(ctx.authority, "/slow"))
    {_conn, "200", "echo:", _headers} = read_response(conn, 1)
  end

  test "a stream whose response steps wait does not hold the next stream", ctx do
    put_sleeper(ctx.tenant, ctx.pipeline, side: :response, policy: :continue)
    conn = connect(ctx.tenant.id)
    conn = send_request(conn, 1, get_headers(ctx.authority, "/slow"))
    # Stream 1's head is in its response steps before stream 3 is sent.
    Process.sleep(100)
    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))

    {conn, "200", "echo:", _headers} = read_response(conn, 3)
    {_conn, "200", "echo:", _headers} = read_response(conn, 1)
  end

  test "the body that arrives while the response steps wait follows the head whole", ctx do
    put_sleeper(ctx.tenant, ctx.pipeline, side: :response, policy: :continue)
    conn = connect(ctx.tenant.id)
    body = String.duplicate("payload ", 50_000)

    conn =
      conn
      |> send_request_streamed(1, post_headers(ctx.authority, "/slow"), body)
      |> open_receive_windows(1, 1_000_000)

    {_conn, "200", echoed, _headers} = read_response(conn, 1)
    assert echoed == "echo:" <> body
  end

  # Through the H1 bridge the translator sends `:exchange_done` and exits
  # while the head is in its steps: the event waits behind the phase, and
  # its exit is no lost notification.
  test "a bridge that finishes while the response steps wait is no leak", ctx do
    tenant = AlterneraProxy.TestHelpers.create_tenant(%{allowed_outbound_protocols: [:http1]})
    put_sleeper(tenant, slow_pipeline(tenant), side: :response, policy: :continue)
    previous = Logger.level()
    Logger.configure(level: :error)
    on_exit(fn -> Logger.configure(level: previous) end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        conn = connect(tenant.id)
        conn = send_request(conn, 1, get_headers(ctx.authority, "/slow"))
        {_conn, "200", "echo:", _headers} = read_response(conn, 1)
      end)

    refute log =~ "stream entry may leak"
  end

  test "a client reset while the response steps wait is honoured", ctx do
    put_sleeper(ctx.tenant, ctx.pipeline, side: :response, policy: :continue)
    conn = connect(ctx.tenant.id)
    conn = send_request(conn, 1, get_headers(ctx.authority, "/slow"))
    Process.sleep(100)
    :ok = :gen_tcp.send(conn.sock, encode_frame(0x3, 0, 1, <<0x8::32>>))

    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))
    {conn, "200", "echo:", _headers} = read_response(conn, 3)

    # The steps' late answer is dropped and the connection serves on.
    Process.sleep(@sleep_ms)
    conn = send_request(conn, 5, get_headers(ctx.authority, "/fast"))
    {_conn, "200", "echo:", _headers} = read_response(conn, 5)
  end

  test "steps that outlast the idle timeout keep the connection open", ctx do
    # The decision sleeps 400 ms, then the response steps sleep 400 ms,
    # each past the connection's 200 ms idle timeout with nothing else on it.
    put_sleeper(ctx.tenant, ctx.pipeline, policy: :continue)
    conn = connect(ctx.tenant.id, idle_timeout_ms: 200)
    conn = send_request(conn, 1, get_headers(ctx.authority, "/slow"))
    {conn, "200", "echo:", _headers} = read_response(conn, 1)

    put_sleeper(ctx.tenant, ctx.pipeline, side: :response, policy: :continue)
    conn = send_request(conn, 3, get_headers(ctx.authority, "/slow"))
    {_conn, "200", "echo:", _headers} = read_response(conn, 3)
  end

  test "a stream whose response body steps wait does not hold the next stream", ctx do
    put_sleeper(ctx.tenant, ctx.pipeline, side: :response_body, policy: :continue)
    conn = connect(ctx.tenant.id)
    conn = send_request(conn, 1, post_headers(ctx.authority, "/slow"), "held")
    Process.sleep(100)
    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))

    {conn, "200", "echo:", _headers} = read_response(conn, 3)
    {_conn, "200", "echo:held", _headers} = read_response(conn, 1)
  end

  test "a response body step past its timeout is stopped and the response replaced", ctx do
    watch_kills(ctx.tenant.id)

    put_sleeper(ctx.tenant, ctx.pipeline,
      side: :response_body,
      policy: :continue,
      timeout_ms: 50
    )

    conn = connect(ctx.tenant.id)
    started = System.monotonic_time(:millisecond)
    conn = send_request(conn, 1, post_headers(ctx.authority, "/slow"), "held")
    {conn, "502", _body, _headers} = read_response(conn, 1)
    assert System.monotonic_time(:millisecond) - started < @sleep_ms
    assert_receive {:step_killed, %{step_id: "sleeper"}}

    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))
    {_conn, "200", "echo:", _headers} = read_response(conn, 3)
  end

  test "a held body whose rules wait does not hold the next stream", ctx do
    # The rules run twice: once on the head with the body assumed (the
    # decision), once on the held body at END_STREAM; each sleeps.
    tenant = body_matching_tenant()
    slow_pipeline(tenant, [@path_slow, @body_held])
    conn = connect(tenant.id)
    conn = send_request(conn, 1, post_headers(ctx.authority, "/slow"), "held")
    # Stream 1's decision is done and its body's pass sleeping.
    Process.sleep(@sleep_ms + 200)
    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))

    {conn, "200", "echo:", _headers} = read_response(conn, 3)
    {_conn, "200", "echo:held", _headers} = read_response(conn, 1)
  end

  test "a client reset while a held body's rules run releases the stream", ctx do
    tenant = body_matching_tenant()
    slow_pipeline(tenant, [@path_slow, @body_held])
    conn = connect(tenant.id)
    conn = send_request(conn, 1, post_headers(ctx.authority, "/slow"), "held")
    # The decision on the head is done; the body's pass is sleeping.
    Process.sleep(@sleep_ms + 200)
    :ok = :gen_tcp.send(conn.sock, encode_frame(0x3, 0, 1, <<0x8::32>>))

    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))
    {conn, "200", "echo:", _headers} = read_response(conn, 3)

    # The pass's late outcome is dropped and the connection serves on.
    Process.sleep(@sleep_ms)
    assert %{held_bytes: 0, claims: 0} = HeldBytesBudget.stats()
    conn = send_request(conn, 5, get_headers(ctx.authority, "/fast"))
    {_conn, "200", "echo:", _headers} = read_response(conn, 5)
  end

  test "a held body's rules past the bound are stopped and the stream answered", ctx do
    tenant = body_matching_tenant()
    slow_pipeline(tenant, [@path_slow, @body_held])
    conn = connect(tenant.id)
    conn = send_head(conn, 1, post_headers(ctx.authority, "/slow") ++ [{"content-length", "4"}])
    # The decision on the head takes its time under the default bound; the
    # body's pass, started at END_STREAM, gets 100 ms.
    Process.sleep(@sleep_ms + 200)
    Application.put_env(:alternera_proxy, :pipeline_decision_timeout_ms, 100)
    on_exit(fn -> Application.delete_env(:alternera_proxy, :pipeline_decision_timeout_ms) end)
    started = System.monotonic_time(:millisecond)
    :ok = :gen_tcp.send(conn.sock, encode_frame(0x0, 0x1, 1, "held"))

    {conn, "502", _body, _headers} = read_response(conn, 1)
    assert System.monotonic_time(:millisecond) - started < @sleep_ms
    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))
    {_conn, "200", "echo:", _headers} = read_response(conn, 3)
  end

  test "a body that cannot be held is matched in the decision's task", ctx do
    # No content-length: the body is not held, and the rules run again with
    # body conditions failing. The `/slow` pipeline matches on its head both
    # times; the body pipeline makes the first pass ask for the body.
    tenant = body_matching_tenant()

    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "reads the body",
      host_pattern: "127.0.0.1",
      enabled: true,
      priority: 5,
      continue: true,
      conditions: [@path_slow, @body_held],
      request_transformations: [%{"type" => "headers", "add" => %{"x-body" => "yes"}}]
    })

    slow_pipeline(tenant)
    conn = connect(tenant.id)

    conn =
      send_request_streamed(conn, 1, post_headers(ctx.authority, "/slow"), "held",
        content_length: false
      )

    # The first pass (two sleepers) is done, the second (one) sleeping.
    Process.sleep(2 * @sleep_ms + 200)
    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))

    {conn, "200", "echo:", _headers} = read_response(conn, 3)
    {_conn, "200", "echo:held", _headers} = read_response(conn, 1)
  end

  test "a held body whose steps wait does not hold the next stream", ctx do
    put_sleeper(ctx.tenant, ctx.pipeline, side: :request_body, policy: :continue)
    conn = connect(ctx.tenant.id)
    conn = send_request(conn, 1, post_headers(ctx.authority, "/slow"), "held")
    Process.sleep(100)
    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))

    {conn, "200", "echo:", _headers} = read_response(conn, 3)
    {_conn, "200", "echo:held", _headers} = read_response(conn, 1)
  end

  test "a client reset while a held body's steps run releases its hold", ctx do
    put_sleeper(ctx.tenant, ctx.pipeline, side: :request_body, policy: :continue)
    conn = connect(ctx.tenant.id)
    conn = send_request(conn, 1, post_headers(ctx.authority, "/slow"), "held")
    Process.sleep(100)
    # The body's claim is kept while its steps run.
    assert HeldBytesBudget.claimants() != []
    :ok = :gen_tcp.send(conn.sock, encode_frame(0x3, 0, 1, <<0x8::32>>))

    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))
    {conn, "200", "echo:", _headers} = read_response(conn, 3)
    assert HeldBytesBudget.claimants() == []

    # The steps' late outcome is dropped and the connection serves on.
    Process.sleep(@sleep_ms)
    assert HeldBytesBudget.claimants() == []
    # Given back once: nothing is left counted (a second release is a no-op).
    assert %{held_bytes: 0, claims: 0} = HeldBytesBudget.stats()
    conn = send_request(conn, 5, get_headers(ctx.authority, "/fast"))
    {_conn, "200", "echo:", _headers} = read_response(conn, 5)
  end

  test "a held body step past its timeout is stopped and the stream answered", ctx do
    watch_kills(ctx.tenant.id)

    put_sleeper(ctx.tenant, ctx.pipeline,
      side: :request_body,
      policy: :continue,
      timeout_ms: 50
    )

    conn = connect(ctx.tenant.id)
    started = System.monotonic_time(:millisecond)
    conn = send_request(conn, 1, post_headers(ctx.authority, "/slow"), "held")
    {conn, "502", _body, _headers} = read_response(conn, 1)
    assert System.monotonic_time(:millisecond) - started < @sleep_ms
    assert_receive {:step_killed, %{step_id: "sleeper"}}

    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))
    {_conn, "200", "echo:", _headers} = read_response(conn, 3)
  end

  test "On error for a dial that failed does not hold the next stream", ctx do
    tenant = AlterneraProxy.TestHelpers.create_tenant()
    on_error_sleeper(tenant)
    conn = connect(tenant.id, auth_info: %{})
    conn = send_request(conn, 1, get_headers("127.0.0.1:#{closed_port()}", "/down"))
    Process.sleep(100)
    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))

    {conn, "200", "echo:", _headers} = read_response(conn, 3)
    {_conn, "502", "connection", _headers} = read_response(conn, 1)
  end

  test "a client reset while On error for a failed dial runs is honoured", ctx do
    tenant = AlterneraProxy.TestHelpers.create_tenant()
    on_error_sleeper(tenant)
    conn = connect(tenant.id, auth_info: %{})
    conn = send_request(conn, 1, get_headers("127.0.0.1:#{closed_port()}", "/down"))
    Process.sleep(100)
    :ok = :gen_tcp.send(conn.sock, encode_frame(0x3, 0, 1, <<0x8::32>>))

    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))
    {conn, "200", "echo:", _headers} = read_response(conn, 3)

    # On error's late answer is dropped and the connection serves on.
    Process.sleep(@sleep_ms)
    conn = send_request(conn, 5, get_headers(ctx.authority, "/fast"))
    {_conn, "200", "echo:", _headers} = read_response(conn, 5)
  end

  test "a mock whose answer's response steps wait does not hold the next stream", ctx do
    slow_mock(ctx.tenant, 0)
    put_sleeper(ctx.tenant, ctx.pipeline, side: :response, policy: :continue)
    conn = connect(ctx.tenant.id)
    conn = send_request(conn, 1, get_headers(ctx.authority, "/slow"))
    Process.sleep(100)
    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))

    {conn, "200", "echo:", _headers} = read_response(conn, 3)
    {_conn, "200", "stored", _headers} = read_response(conn, 1)
  end

  test "a mock's response step past its timeout is stopped and the answer replaced", ctx do
    watch_kills(ctx.tenant.id)
    slow_mock(ctx.tenant, 0)
    put_sleeper(ctx.tenant, ctx.pipeline, side: :response, policy: :continue, timeout_ms: 50)
    conn = connect(ctx.tenant.id)
    started = System.monotonic_time(:millisecond)
    conn = send_request(conn, 1, get_headers(ctx.authority, "/slow"))
    {conn, "502", _body, _headers} = read_response(conn, 1)
    assert System.monotonic_time(:millisecond) - started < @sleep_ms
    assert_receive {:step_killed, %{step_id: "sleeper", phase: :response}}

    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))
    {_conn, "200", "echo:", _headers} = read_response(conn, 3)
  end

  test "the body a client sends while a mock's answer is in its steps is dropped", ctx do
    slow_mock(ctx.tenant, 0)
    put_sleeper(ctx.tenant, ctx.pipeline, side: :response, policy: :continue)
    conn = connect(ctx.tenant.id)
    conn = send_head(conn, 1, post_headers(ctx.authority, "/slow") ++ [{"content-length", "8"}])
    Process.sleep(100)
    :ok = :gen_tcp.send(conn.sock, encode_frame(0x0, 0x0, 1, "late"))
    :ok = :gen_tcp.send(conn.sock, encode_frame(0x0, 0x1, 1, "body"))

    {conn, "200", "stored", _headers} = read_response(conn, 1)
    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))
    {_conn, "200", "echo:", _headers} = read_response(conn, 3)
  end

  test "a client reset while a mock's answer is in its steps is honoured", ctx do
    slow_mock(ctx.tenant, 0)
    put_sleeper(ctx.tenant, ctx.pipeline, side: :response, policy: :continue)
    conn = connect(ctx.tenant.id)
    conn = send_request(conn, 1, get_headers(ctx.authority, "/slow"))
    Process.sleep(100)
    :ok = :gen_tcp.send(conn.sock, encode_frame(0x3, 0, 1, <<0x8::32>>))

    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))
    {conn, "200", "echo:", _headers} = read_response(conn, 3)

    # The steps' late answer is dropped and the connection serves on.
    Process.sleep(@sleep_ms)
    conn = send_request(conn, 5, get_headers(ctx.authority, "/fast"))
    {_conn, "200", "echo:", _headers} = read_response(conn, 5)
  end

  # A pipeline for every request whose On error sleeps, then answers with
  # the error's status and type.
  defp on_error_sleeper(tenant) do
    pipeline =
      AlterneraProxy.Pipelines.Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "slow",
        host_pattern: "127.0.0.1",
        enabled: true,
        implementation: [%{"id" => "upstream", "plugin" => "upstream"}],
        on_error: [
          %{
            "plugin" => "respond",
            "settings" => %{
              "status" => "${error.status}",
              "body" => "${error.type}",
              "content_type" => "text/plain"
            }
          }
        ]
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    warm_cache(tenant)
    identity = %{tenant_id: tenant.id, pipeline_id: pipeline.id, pipeline_name: "slow"}
    settings = %{"side" => "response", "direction" => "response"}
    # A path of its own: a step's outcome is kept by its path.
    sleeper = Runner.prepare_with(Sleeper, settings, "on_error/9", identity, "sleeper", [])

    cached =
      Enum.map(Pipelines.Engine.cached_pipelines(tenant.id), fn %{on_error: on_error} = entry ->
        %{entry | on_error: %{on_error | response: [sleeper | on_error.response]}}
      end)

    :ets.insert(:pipelines_cache, {{tenant.id, :pipelines}, cached})
  end

  # A request head with no END_STREAM: the body follows in frames the
  # test sends itself.
  defp send_head(conn, sid, headers) do
    {:ok, block, hpack} = H2HpackCodecPair.encode(conn.hpack, headers)
    :ok = :gen_tcp.send(conn.sock, encode_frame(0x1, 0x4, sid, block))
    %{conn | hpack: hpack}
  end

  # A loopback port nothing listens on: a dial to it is refused.
  defp closed_port do
    {:ok, listener} = :gen_tcp.listen(0, [:binary])
    {:ok, port} = :inet.port(listener)
    :ok = :gen_tcp.close(listener)
    port
  end

  test "a decision past its bound is stopped and the stream answered 502", ctx do
    Application.put_env(:alternera_proxy, :pipeline_decision_timeout_ms, 100)
    on_exit(fn -> Application.delete_env(:alternera_proxy, :pipeline_decision_timeout_ms) end)

    conn = connect(ctx.tenant.id)
    conn = send_request(conn, 1, get_headers(ctx.authority, "/slow"))
    {conn, "502", _body, _headers} = read_response(conn, 1)

    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))
    {_conn, "200", "echo:", _headers} = read_response(conn, 3)
  end
end
