defmodule Alternera.Proxy.Streaming.H2MockWaitTest do
  @moduledoc """
  A mock that can wait (a response delay, a concurrency limit, a response
  script) executes in a task of its own over HTTP/2
  (`H2HolderCodec.await_mock/5`): the connection's other streams, its PINGs
  and its window updates go on meanwhile. Each way into a mock: on the
  request's head, on a stream held for its body, and in place of a
  pipeline's answer. A cancelled stream gives its slot or queue place back,
  a wait outlasts the connection's idle timeout, and a mock that overruns
  every wait it can have is stopped.

  async: false — the rows are written by the application's recorder
  buffers, which reach the test's sandbox only in shared mode.
  """
  use ExUnit.Case, async: false

  import Alternera.H2TestClient

  alias Alternera.Pipelines
  alias Alternera.Pipelines.Pipeline
  alias Alternera.SettingsCache
  alias Alternera.Testing.{MockConcurrency, Test, TestMatcher}

  # Long enough to tell a wait apart from the work around it (a PING answered
  # in under half of it, two waits overlapping in under two of it, an idle
  # timeout and a mock bound of 100 ms it outlasts), short enough that the
  # tests that wait it out do not each cost the suite most of a second.
  @delay_ms 200

  defmodule EchoPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts), do: Plug.Conn.send_resp(conn, 200, "upstream")
  end

  setup do
    Alternera.TestHelpers.checkout_proxy_repos!()
    tenant = Alternera.TestHelpers.create_tenant()
    on_exit(fn -> TestMatcher.invalidate_for_tenant(tenant.id) end)
    {:ok, tenant: tenant, authority: "127.0.0.1:#{start_bandit({EchoPlug, []})}"}
  end

  defp mock!(tenant, path, attrs \\ %{}) do
    test =
      Test
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(
          %{
            tenant_id: tenant.id,
            name: "mock #{path}",
            type: :mock,
            enabled: true,
            priority: 100,
            conditions: %{
              "1" => %{
                "type" => "path",
                "pattern" => path,
                "operator" => "equals",
                "enabled" => true
              }
            },
            status_code: 200,
            response_text_body: "stored"
          },
          attrs
        )
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    :ok = TestMatcher.invalidate_test_list_cache(tenant.id)
    :ok = TestMatcher.invalidate_host_no_match_cache(tenant.id)
    test
  end

  defp answering_pipeline!(tenant, path) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Alternera.PipelineFactory.to_flow(%{
        tenant_id: tenant.id,
        name: "answers",
        host_pattern: "127.0.0.1",
        enabled: true,
        priority: 10,
        conditions: [%{"type" => "path", "operator" => "equals", "pattern" => path}],
        on_receive: [
          %{"id" => "respond", "plugin" => "respond", "settings" => %{"status" => 503}}
        ]
      })
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)

    Pipelines.Engine.clear_cache(tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)
  end

  defp reset(conn, sid),
    do: :ok = :gen_tcp.send(conn.sock, encode_frame(0x3, 0, sid, <<0x8::32>>))

  defp await_ends(conn, []), do: conn

  defp await_ends(conn, sids) do
    case recv_content_frame(conn) do
      {{:data, sid, true, _payload, _size}, conn} -> await_ends(conn, sids -- [sid])
      {_frame, conn} -> await_ends(conn, sids)
    end
  end

  defp usage_reaches(test, expected, attempts \\ 200)

  defp usage_reaches(test, expected, 0),
    do: assert(MockConcurrency.usage(test.id) == expected)

  defp usage_reaches(test, expected, attempts) do
    if MockConcurrency.usage(test.id) != expected do
      Process.sleep(10)
      usage_reaches(test, expected, attempts - 1)
    end
  end

  defp elapsed_ms(started), do: System.monotonic_time(:millisecond) - started

  test "two delayed mocks on one connection overlap", ctx do
    mock = mock!(ctx.tenant, "/delayed", %{response_delay_ms: @delay_ms, concurrency_limit: 10})

    started = System.monotonic_time(:millisecond)
    conn = connect(ctx.tenant.id)
    conn = send_request(conn, 1, get_headers(ctx.authority, "/delayed"))
    conn = send_request(conn, 3, get_headers(ctx.authority, "/delayed"))

    # Both in their delay at once: the limit counts streams, not connections.
    usage_reaches(mock, %{active: 2, queued: 0})

    await_ends(conn, [1, 3])
    assert elapsed_ms(started) < 2 * @delay_ms
  end

  test "a PING is answered during a delay", ctx do
    mock!(ctx.tenant, "/delayed", %{response_delay_ms: @delay_ms})

    conn = connect(ctx.tenant.id)
    conn = send_request(conn, 1, get_headers(ctx.authority, "/delayed"))

    started = System.monotonic_time(:millisecond)
    :ok = :gen_tcp.send(conn.sock, encode_frame(0x6, 0, 0, "12345678"))
    conn = await_ping(conn, "12345678")
    assert elapsed_ms(started) < div(@delay_ms, 2)

    {_conn, "200", "stored", _headers} = read_response(conn, 1)
  end

  defp await_ping(conn, payload) do
    case recv_frame(conn) do
      {{:ping, true, ^payload}, conn} -> conn
      {{:settings, _ack, _}, conn} -> await_ping(conn, payload)
      {{:window_update, _sid, _}, conn} -> await_ping(conn, payload)
    end
  end

  test "a stream that sends a body queues it behind the delay", ctx do
    mock!(ctx.tenant, "/delayed", %{response_delay_ms: @delay_ms})
    mock!(ctx.tenant, "/fast")

    conn = connect(ctx.tenant.id)
    body = String.duplicate("payload ", 1_000)
    conn = send_request(conn, 1, post_headers(ctx.authority, "/delayed"), body)
    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))

    {conn, "200", "stored", _headers} = read_response(conn, 3)
    {_conn, "200", "stored", _headers} = read_response(conn, 1)
  end

  test "a stream held for its body does not hold the next stream", ctx do
    mock!(ctx.tenant, "/held", %{
      response_delay_ms: @delay_ms,
      response_script: ~s|return "got:" .. req.body|
    })

    mock!(ctx.tenant, "/fast")

    conn = connect(ctx.tenant.id)
    conn = send_request(conn, 1, post_headers(ctx.authority, "/held"), "the body")
    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))

    {conn, "200", "stored", _headers} = read_response(conn, 3)
    {_conn, "200", "got:the body", _headers} = read_response(conn, 1)
  end

  test "a switched mock in place of a pipeline's answer does not hold the next stream", ctx do
    answering_pipeline!(ctx.tenant, "/answered")
    mock!(ctx.tenant, "/answered", %{response_delay_ms: @delay_ms, answer_over_pipeline: true})
    mock!(ctx.tenant, "/fast")

    conn = connect(ctx.tenant.id)
    conn = send_request(conn, 1, get_headers(ctx.authority, "/answered"))
    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))

    {conn, "200", "stored", _headers} = read_response(conn, 3)
    {_conn, "200", "stored", _headers} = read_response(conn, 1)
  end

  test "a cancelled stream gives back its slot and its queue place", ctx do
    mock =
      mock!(ctx.tenant, "/delayed", %{
        response_delay_ms: 5_000,
        concurrency_limit: 1,
        queue_size: 1
      })

    mock!(ctx.tenant, "/fast")

    conn = connect(ctx.tenant.id)
    conn = send_request(conn, 1, get_headers(ctx.authority, "/delayed"))
    usage_reaches(mock, %{active: 1, queued: 0})
    conn = send_request(conn, 3, get_headers(ctx.authority, "/delayed"))
    usage_reaches(mock, %{active: 1, queued: 1})

    reset(conn, 3)
    usage_reaches(mock, %{active: 1, queued: 0})
    reset(conn, 1)
    usage_reaches(mock, %{active: 0, queued: 0})

    conn = send_request(conn, 5, get_headers(ctx.authority, "/fast"))
    {_conn, "200", "stored", _headers} = read_response(conn, 5)
  end

  test "a held stream cancelled in its wait gives its slot back", ctx do
    mock =
      mock!(ctx.tenant, "/held", %{
        response_delay_ms: 5_000,
        concurrency_limit: 1,
        response_script: ~s|return req.body|
      })

    mock!(ctx.tenant, "/fast")

    conn = connect(ctx.tenant.id)
    conn = send_request(conn, 1, post_headers(ctx.authority, "/held"), "the body")
    usage_reaches(mock, %{active: 1, queued: 0})

    reset(conn, 1)
    usage_reaches(mock, %{active: 0, queued: 0})

    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))
    {_conn, "200", "stored", _headers} = read_response(conn, 3)
  end

  test "a switched mock cancelled in its wait leaves the connection serving", ctx do
    answering_pipeline!(ctx.tenant, "/answered")

    mock =
      mock!(ctx.tenant, "/answered", %{
        response_delay_ms: 5_000,
        concurrency_limit: 1,
        answer_over_pipeline: true
      })

    mock!(ctx.tenant, "/fast")

    conn = connect(ctx.tenant.id)
    conn = send_request(conn, 1, get_headers(ctx.authority, "/answered"))
    usage_reaches(mock, %{active: 1, queued: 0})

    reset(conn, 1)
    usage_reaches(mock, %{active: 0, queued: 0})

    conn = send_request(conn, 3, get_headers(ctx.authority, "/fast"))
    {_conn, "200", "stored", _headers} = read_response(conn, 3)
  end

  test "a delay outlasts the connection's idle timeout", ctx do
    mock!(ctx.tenant, "/delayed", %{response_delay_ms: @delay_ms})

    conn = connect(ctx.tenant.id, idle_timeout_ms: 100)
    conn = send_request(conn, 1, get_headers(ctx.authority, "/delayed"))

    {_conn, "200", "stored", _headers} = read_response(conn, 1)
  end

  test "a mock past its bound is stopped and the stream goes upstream", ctx do
    Application.put_env(:alternera, :mock_execution_bound_ms, 100)
    on_exit(fn -> Application.delete_env(:alternera, :mock_execution_bound_ms) end)

    mock =
      mock!(ctx.tenant, "/delayed", %{
        concurrency_limit: 1,
        response_script: "return { delay = 5000 }"
      })

    conn = connect(ctx.tenant.id)
    conn = send_request(conn, 1, get_headers(ctx.authority, "/delayed"))
    {_conn, "200", "upstream", _headers} = read_response(conn, 1)

    usage_reaches(mock, %{active: 0, queued: 0})
  end

  test "a mock task that dies is noticed at once and the stream goes upstream", ctx do
    mock = mock!(ctx.tenant, "/delayed", %{response_delay_ms: 5_000, concurrency_limit: 1})

    conn = connect(ctx.tenant.id)
    conn = send_request(conn, 1, get_headers(ctx.authority, "/delayed"))
    usage_reaches(mock, %{active: 1, queued: 0})

    started = System.monotonic_time(:millisecond)
    Process.exit(mock_task(), :kill)
    {_conn, "200", "upstream", _headers} = read_response(conn, 1)
    assert elapsed_ms(started) < 1_000

    usage_reaches(mock, %{active: 0, queued: 0})
  end

  # The task executing this test's mock: the one under the codecs' task
  # supervisors (`PhaseTask.supervisor/0`) whose callers lead back to this
  # test.
  defp mock_task do
    test = self()

    [pid] =
      Alternera.Proxy.Streaming.PhaseTask.Supervisors
      |> PartitionSupervisor.which_children()
      |> Enum.flat_map(fn {_partition, supervisor, _type, _modules} ->
        Task.Supervisor.children(supervisor)
      end)
      |> Enum.filter(fn pid ->
        case Process.info(pid, :dictionary) do
          {:dictionary, dict} -> test in Keyword.get(dict, :"$callers", [])
          nil -> false
        end
      end)

    pid
  end

  test "a mock's stored delay is not cut short by the bound", ctx do
    Application.put_env(:alternera, :mock_execution_bound_ms, 100)
    on_exit(fn -> Application.delete_env(:alternera, :mock_execution_bound_ms) end)

    mock!(ctx.tenant, "/delayed", %{response_delay_ms: @delay_ms})

    conn = connect(ctx.tenant.id)
    conn = send_request(conn, 1, get_headers(ctx.authority, "/delayed"))
    {_conn, "200", "stored", _headers} = read_response(conn, 1)
  end

  test "past MAX_CONCURRENT_STREAMS a mock waits on the connection", ctx do
    tenant =
      ctx.tenant
      |> Ash.Changeset.for_update(:update, %{inbound_http2_max_concurrent_streams: 1},
        authorize?: false
      )
      |> Ash.update!(authorize?: false)

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    mock!(tenant, "/delayed", %{response_delay_ms: @delay_ms})

    conn = connect(tenant.id)
    started = System.monotonic_time(:millisecond)
    conn = send_request(conn, 1, get_headers(ctx.authority, "/delayed"))
    conn = send_request(conn, 3, get_headers(ctx.authority, "/delayed"))
    conn = send_request(conn, 5, get_headers(ctx.authority, "/delayed"))

    await_ends(conn, [1, 3, 5])
    assert elapsed_ms(started) >= 2 * @delay_ms - 50
  end
end
