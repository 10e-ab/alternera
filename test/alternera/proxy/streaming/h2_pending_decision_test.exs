defmodule Alternera.Proxy.Streaming.H2PendingDecisionTest do
  @moduledoc """
  The HTTP/2 codec runs a stream's request-phase pipeline decision in a
  task of its own and keeps serving the connection's other streams while
  it waits (`H2HolderCodec.start_decision/5`): a stream whose pipeline
  sleeps does not hold the next stream behind it. DATA the client sends
  meanwhile is queued and reaches the upstream once the decision lands; a
  client reset while the decision is pending is honoured and the late
  outcome ignored; a decision past its wall-clock bound is stopped and the
  stream answered 504, the connection living on; a step past its own
  timeout is stopped with the task (`Pipelines.StepWatchdog`) and the
  stream answered 504 at once, naming the step.

  The response side runs the same way (`H2HolderCodec.start_phase/7`): a
  stream whose response head or response body steps sleep does not hold
  the next stream, what the upstream sends meanwhile follows the head
  whole, and a client reset while they run is honoured. So do the request
  side's phases before the upstream is dialled: the rules again on a held
  body, the rules on a body that cannot be held (in the decision's task), a
  held body's steps and On error for a dial that failed; and the response
  steps on a mock's answer.

  The two tests that check the instance's held-bytes budget comes back to
  nothing after a reset are in `H2PendingDecisionHeldTest`, which runs
  serial.
  """
  use ExUnit.Case, async: true

  import Alternera.H2PendingDecisionHelpers
  import Alternera.H2TestClient
  import Alternera.PipelineFactory, only: [insert_pipeline: 1]

  alias Alternera.H2PendingSleeper
  alias Alternera.LogLevelHelpers
  alias Alternera.Pipelines
  alias Alternera.Pipelines.Runner
  alias Alternera.Proxy.Streaming.H2HolderCodec
  alias Alternera.Proxy.Streaming.H2HpackCodecPair
  alias Alternera.Testing.{Test, TestMatcher}

  @sleep_ms H2PendingSleeper.sleep_ms()

  setup do
    # Private ownership: the codec runs in the test's tree, and the phase
    # tasks, holders and translators it starts take on its `$callers`.
    Alternera.TestHelpers.checkout_proxy_repos!(shared: false)
    # The `H2PendingSleeper` steps this test's streams run report to it.
    Alternera.ScopedEnv.put_test_override(:h2_pending_decision_gate, self())
    test_pid = self()
    on_exit(fn -> stop_own_holders(test_pid) end)
    tenant = Alternera.TestHelpers.create_tenant()
    pipeline = slow_pipeline(tenant)

    {:ok, tenant: tenant, pipeline: pipeline, authority: "127.0.0.1:#{start_echo_upstream()}"}
  end

  # A PING and its ACK: the codec handles frames in order, so the ACK means
  # every frame sent before it has been handled. Frames that arrive first
  # are kept for `read_response/2`.
  defp sync(conn) do
    payload = :crypto.strong_rand_bytes(8)
    :ok = :gen_tcp.send(conn.sock, encode_frame(0x6, 0, 0, payload))
    await_ping_ack(conn, payload, [])
  end

  defp await_ping_ack(conn, payload, kept) do
    case recv_frame(conn) do
      {{:ping, true, ^payload}, conn} -> %{conn | pending: Enum.reverse(kept) ++ conn.pending}
      {frame, conn} -> await_ping_ack(conn, payload, [frame | kept])
    end
  end

  # The kill a served exchange reports for the Metrics tab
  # (`[:alternera, :pipelines, :step, :killed]`), this test's tenant's
  # alone, as `{:step_killed, metadata}`.
  defp watch_kills(tenant_id) do
    id = {__MODULE__, make_ref()}

    :telemetry.attach(
      id,
      [:alternera, :pipelines, :step, :killed],
      &__MODULE__.forward_kill/4,
      {self(), tenant_id}
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  @doc false
  def forward_kill(_event, _measurements, %{tenant_id: tenant_id} = meta, {pid, tenant_id}),
    do: send(pid, {:step_killed, meta})

  def forward_kill(_event, _measurements, _meta, _config), do: :ok

  test "a stream whose decision waits does not hold the next stream", ctx do
    conn = connect(ctx.tenant.id)
    conn = send_request(conn, 1, get_headers(ctx.authority, "/slow"))
    sleeper = await_sleeper()
    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))

    # Stream 3's response is the first content frame: stream 1 is still
    # deciding. Then stream 1's arrives.
    {conn, "200", "echo:", _headers} = read_response(conn, 3)
    release(sleeper)
    {_conn, "200", "echo:", _headers} = read_response(conn, 1)
  end

  test "DATA sent while the decision is pending reaches the upstream", ctx do
    conn = connect(ctx.tenant.id)
    body = String.duplicate("payload ", 1_000)
    conn = send_request(conn, 1, post_headers(ctx.authority, "/slow"), body)
    sleeper = await_sleeper()
    # The DATA frame is handled (queued) while the decision still runs.
    conn = sync(conn)
    release(sleeper)

    {_conn, "200", echoed, _headers} = read_response(conn, 1)
    assert echoed == "echo:" <> body
  end

  test "a client reset while the decision is pending is honoured", ctx do
    conn = connect(ctx.tenant.id)
    conn = send_request(conn, 1, get_headers(ctx.authority, "/slow"))
    sleeper = await_sleeper()
    # RST_STREAM(CANCEL) on stream 1 while its decision sleeps.
    :ok = :gen_tcp.send(conn.sock, encode_frame(0x3, 0, 1, <<0x8::32>>))

    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))
    {conn, "200", "echo:", _headers} = read_response(conn, 3)

    # The late outcome is ignored and the connection serves on.
    release_and_await_end(sleeper)
    conn = send_request(conn, 5, get_headers(ctx.authority, "/fast"))
    {_conn, "200", "echo:", _headers} = read_response(conn, 5)
  end

  test "a step past its timeout is stopped with its task and the stream answered", ctx do
    # The step sleeps 10 s under a 50 ms timeout, with a policy of
    # `continue` that cannot apply: the decision's process is killed and
    # the stream answered as a pipeline failure, without the whole sleep.
    watch_kills(ctx.tenant.id)
    put_sleeper(ctx.tenant, ctx.pipeline, policy: :continue, timeout_ms: 50)
    conn = connect(ctx.tenant.id)
    started = System.monotonic_time(:millisecond)
    conn = send_request(conn, 1, get_headers(ctx.authority, "/slow"))
    {conn, "504", _body, _headers} = read_response(conn, 1)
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
    sleeper = await_sleeper()
    # The DATA frame is queued behind the decision, which then hands it on
    # to the mock.
    conn = sync(conn)
    release(sleeper)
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
    {conn, "504", _body, _headers} = read_response(conn, 1)
    assert System.monotonic_time(:millisecond) - started < @sleep_ms
    assert_receive {:step_killed, %{step_id: "sleeper", phase: :response}}

    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))
    {_conn, "200", "echo:", _headers} = read_response(conn, 3)
  end

  test "a response step that keeps its time runs in its task", ctx do
    put_sleeper(ctx.tenant, ctx.pipeline, side: :response, policy: :continue)
    conn = connect(ctx.tenant.id)
    conn = send_request(conn, 1, get_headers(ctx.authority, "/slow"))
    sleeper = await_sleeper()
    refute sleeper == conn.codec
    release(sleeper)
    {_conn, "200", "echo:", _headers} = read_response(conn, 1)
  end

  test "a stream whose response steps wait does not hold the next stream", ctx do
    put_sleeper(ctx.tenant, ctx.pipeline, side: :response, policy: :continue)
    conn = connect(ctx.tenant.id)
    conn = send_request(conn, 1, get_headers(ctx.authority, "/slow"))
    # Stream 1's head is in its response steps before stream 3 is sent.
    sleeper = await_sleeper()
    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))

    {conn, "200", "echo:", _headers} = read_response(conn, 3)
    release(sleeper)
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

    # The head is in its steps; the upstream's body (an echo of what was
    # already sent) arrives meanwhile. Nothing the test can see marks its
    # arrival, so the steps are held for a while before they finish.
    sleeper = await_sleeper()
    Process.sleep(100)
    release(sleeper)

    {_conn, "200", echoed, _headers} = read_response(conn, 1)
    assert echoed == "echo:" <> body
  end

  # Through the H1 bridge the translator sends `:exchange_done` and exits
  # while the head is in its steps: the event waits behind the phase, and
  # its exit is no lost notification.
  test "a bridge that finishes while the response steps wait is no leak", ctx do
    tenant = Alternera.TestHelpers.create_tenant(%{allowed_outbound_protocols: [:http1]})
    put_sleeper(tenant, slow_pipeline(tenant), side: :response, policy: :continue)
    LogLevelHelpers.raise_module_level(H2HolderCodec, :error)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        conn = connect(tenant.id)
        conn = send_request(conn, 1, get_headers(ctx.authority, "/slow"))
        # The bodiless response ends the bridge's exchange at once; nothing
        # the test can see marks the translator's exit, so the steps are
        # held for a while before they finish.
        sleeper = await_sleeper()
        Process.sleep(100)
        release(sleeper)
        {_conn, "200", "echo:", _headers} = read_response(conn, 1)
      end)

    refute log =~ "stream entry may leak"
  end

  test "a client reset while the response steps wait is honoured", ctx do
    put_sleeper(ctx.tenant, ctx.pipeline, side: :response, policy: :continue)
    conn = connect(ctx.tenant.id)
    conn = send_request(conn, 1, get_headers(ctx.authority, "/slow"))
    sleeper = await_sleeper()
    :ok = :gen_tcp.send(conn.sock, encode_frame(0x3, 0, 1, <<0x8::32>>))

    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))
    {conn, "200", "echo:", _headers} = read_response(conn, 3)

    # The steps' late answer is dropped and the connection serves on.
    release_and_await_end(sleeper)
    conn = send_request(conn, 5, get_headers(ctx.authority, "/fast"))
    {_conn, "200", "echo:", _headers} = read_response(conn, 5)
  end

  test "steps that outlast the idle timeout keep the connection open", ctx do
    # The decision is held 1.25 s, then the response steps as long, each
    # past the connection's 1 s idle timeout with nothing else on it. The
    # timeout also runs while the test gets to its next request, which took a
    # busy CI runner more than 50 ms.
    put_sleeper(ctx.tenant, ctx.pipeline, policy: :continue)
    conn = connect(ctx.tenant.id, idle_timeout_ms: 1_000)
    conn = send_request(conn, 1, get_headers(ctx.authority, "/slow"))
    hold_past_idle_timeout(await_sleeper())
    {conn, "200", "echo:", _headers} = read_response(conn, 1)

    put_sleeper(ctx.tenant, ctx.pipeline, side: :response, policy: :continue)
    conn = send_request(conn, 3, get_headers(ctx.authority, "/slow"))
    hold_past_idle_timeout(await_sleeper())
    {_conn, "200", "echo:", _headers} = read_response(conn, 3)
  end

  # The idle timeout has to pass while the step runs: a fixed wait is the
  # point here.
  defp hold_past_idle_timeout(sleeper) do
    Process.sleep(1_250)
    release(sleeper)
  end

  test "a stream whose response body steps wait does not hold the next stream", ctx do
    put_sleeper(ctx.tenant, ctx.pipeline, side: :response_body, policy: :continue)
    conn = connect(ctx.tenant.id)
    conn = send_request(conn, 1, post_headers(ctx.authority, "/slow"), "held")
    sleeper = await_sleeper()
    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))

    {conn, "200", "echo:", _headers} = read_response(conn, 3)
    release(sleeper)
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
    {conn, "504", _body, _headers} = read_response(conn, 1)
    assert System.monotonic_time(:millisecond) - started < @sleep_ms
    assert_receive {:step_killed, %{step_id: "sleeper"}}

    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))
    {_conn, "200", "echo:", _headers} = read_response(conn, 3)
  end

  test "a held body whose rules wait does not hold the next stream", ctx do
    # The rules run twice: once on the head with the body assumed (the
    # decision), once on the held body at END_STREAM; each sleeps.
    tenant = body_matching_tenant()
    slow_pipeline(tenant, [path_slow(), body_held()])
    conn = connect(tenant.id)
    conn = send_request(conn, 1, post_headers(ctx.authority, "/slow"), "held")
    # Stream 1's decision is done and its body's pass sleeping.
    release(await_sleeper())
    sleeper = await_sleeper()
    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))

    {conn, "200", "echo:", _headers} = read_response(conn, 3)
    release(sleeper)
    {_conn, "200", "echo:held", _headers} = read_response(conn, 1)
  end

  test "a held body's rules past the bound are stopped and the stream answered", ctx do
    tenant = body_matching_tenant()
    slow_pipeline(tenant, [path_slow(), body_held()])
    conn = connect(tenant.id)
    conn = send_head(conn, 1, post_headers(ctx.authority, "/slow") ++ [{"content-length", "4"}])
    # The decision on the head takes its time under the default bound and
    # lands; the body's pass, started at END_STREAM, gets 100 ms and is left
    # to run out its 10 s.
    release_and_await_end(await_sleeper())
    Alternera.ScopedEnv.put_test_override(:pipeline_decision_timeout_ms, 100)
    started = System.monotonic_time(:millisecond)
    :ok = :gen_tcp.send(conn.sock, encode_frame(0x0, 0x1, 1, "held"))

    {conn, "504", _body, _headers} = read_response(conn, 1)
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
      conditions: [path_slow(), body_held()],
      request_transformations: [%{"type" => "headers", "add" => %{"x-body" => "yes"}}]
    })

    slow_pipeline(tenant)
    conn = connect(tenant.id)

    conn =
      send_request_streamed(conn, 1, post_headers(ctx.authority, "/slow"), "held",
        content_length: false
      )

    # The first pass (two sleepers) is done, the second (one) sleeping.
    release(await_sleeper())
    release(await_sleeper())
    sleeper = await_sleeper()
    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))

    {conn, "200", "echo:", _headers} = read_response(conn, 3)
    release(sleeper)
    {_conn, "200", "echo:held", _headers} = read_response(conn, 1)
  end

  test "a held body whose steps wait does not hold the next stream", ctx do
    put_sleeper(ctx.tenant, ctx.pipeline, side: :request_body, policy: :continue)
    conn = connect(ctx.tenant.id)
    conn = send_request(conn, 1, post_headers(ctx.authority, "/slow"), "held")
    sleeper = await_sleeper()
    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))

    {conn, "200", "echo:", _headers} = read_response(conn, 3)
    release(sleeper)
    {_conn, "200", "echo:held", _headers} = read_response(conn, 1)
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
    {conn, "504", _body, _headers} = read_response(conn, 1)
    assert System.monotonic_time(:millisecond) - started < @sleep_ms
    assert_receive {:step_killed, %{step_id: "sleeper"}}

    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))
    {_conn, "200", "echo:", _headers} = read_response(conn, 3)
  end

  test "On error for a dial that failed does not hold the next stream", ctx do
    tenant = Alternera.TestHelpers.create_tenant()
    on_error_sleeper(tenant)
    conn = connect(tenant.id, auth_info: %{})
    conn = send_request(conn, 1, get_headers("127.0.0.1:#{closed_port()}", "/down"))
    sleeper = await_sleeper()
    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))

    {conn, "200", "echo:", _headers} = read_response(conn, 3)
    release(sleeper)
    {_conn, "502", "connection", _headers} = read_response(conn, 1)
  end

  test "a client reset while On error for a failed dial runs is honoured", ctx do
    tenant = Alternera.TestHelpers.create_tenant()
    on_error_sleeper(tenant)
    conn = connect(tenant.id, auth_info: %{})
    conn = send_request(conn, 1, get_headers("127.0.0.1:#{closed_port()}", "/down"))
    sleeper = await_sleeper()
    :ok = :gen_tcp.send(conn.sock, encode_frame(0x3, 0, 1, <<0x8::32>>))

    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))
    {conn, "200", "echo:", _headers} = read_response(conn, 3)

    # On error's late answer is dropped and the connection serves on.
    release_and_await_end(sleeper)
    conn = send_request(conn, 5, get_headers(ctx.authority, "/fast"))
    {_conn, "200", "echo:", _headers} = read_response(conn, 5)
  end

  test "a mock whose answer's response steps wait does not hold the next stream", ctx do
    slow_mock(ctx.tenant, 0)
    put_sleeper(ctx.tenant, ctx.pipeline, side: :response, policy: :continue)
    conn = connect(ctx.tenant.id)
    conn = send_request(conn, 1, get_headers(ctx.authority, "/slow"))
    sleeper = await_sleeper()
    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))

    {conn, "200", "echo:", _headers} = read_response(conn, 3)
    release(sleeper)
    {_conn, "200", "stored", _headers} = read_response(conn, 1)
  end

  test "a mock's response step past its timeout is stopped and the answer replaced", ctx do
    watch_kills(ctx.tenant.id)
    slow_mock(ctx.tenant, 0)
    put_sleeper(ctx.tenant, ctx.pipeline, side: :response, policy: :continue, timeout_ms: 50)
    conn = connect(ctx.tenant.id)
    started = System.monotonic_time(:millisecond)
    conn = send_request(conn, 1, get_headers(ctx.authority, "/slow"))
    {conn, "504", _body, _headers} = read_response(conn, 1)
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
    sleeper = await_sleeper()
    :ok = :gen_tcp.send(conn.sock, encode_frame(0x0, 0x0, 1, "late"))
    :ok = :gen_tcp.send(conn.sock, encode_frame(0x0, 0x1, 1, "body"))
    # The body is handled while the answer is still in its steps.
    conn = sync(conn)
    release(sleeper)

    {conn, "200", "stored", _headers} = read_response(conn, 1)
    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))
    {_conn, "200", "echo:", _headers} = read_response(conn, 3)
  end

  test "a client reset while a mock's answer is in its steps is honoured", ctx do
    slow_mock(ctx.tenant, 0)
    put_sleeper(ctx.tenant, ctx.pipeline, side: :response, policy: :continue)
    conn = connect(ctx.tenant.id)
    conn = send_request(conn, 1, get_headers(ctx.authority, "/slow"))
    sleeper = await_sleeper()
    :ok = :gen_tcp.send(conn.sock, encode_frame(0x3, 0, 1, <<0x8::32>>))

    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))
    {conn, "200", "echo:", _headers} = read_response(conn, 3)

    # The steps' late answer is dropped and the connection serves on.
    release_and_await_end(sleeper)
    conn = send_request(conn, 5, get_headers(ctx.authority, "/fast"))
    {_conn, "200", "echo:", _headers} = read_response(conn, 5)
  end

  # A pipeline for every request whose On error sleeps, then answers with
  # the error's status and type.
  defp on_error_sleeper(tenant) do
    pipeline =
      Alternera.Pipelines.Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "slow",
        host_pattern: "127.0.0.1",
        enabled: true,
        implementation: [%{"id" => "upstream", "type" => "upstream"}],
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
    sleeper =
      Runner.prepare_with(H2PendingSleeper, settings, "on_error/9", identity, "sleeper", [])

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

  test "a decision past its bound is stopped and the stream answered 504", ctx do
    Alternera.ScopedEnv.put_test_override(:pipeline_decision_timeout_ms, 100)

    conn = connect(ctx.tenant.id)
    conn = send_request(conn, 1, get_headers(ctx.authority, "/slow"))
    {conn, "504", _body, _headers} = read_response(conn, 1)

    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))
    {_conn, "200", "echo:", _headers} = read_response(conn, 3)
  end
end
