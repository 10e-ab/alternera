defmodule Alternera.Proxy.Streaming.PipelinePhaseTimeTest do
  @moduledoc """
  Both forward doors: the row's `pipeline_time` counts a held body's phase
  and the response head phase whole (`Pipelines.Runner.charge_phase/3`),
  not only the time the steps ran. The execution keeps each step's own
  time, so the row's request and response time are above what the steps
  of those phases add up to: the rest is the door's (decoding, encoding,
  the phase around the steps). Before the phases were timed the two were
  equal.

  async: false — the rows are written by the application's recorder buffer,
  which reaches the test's sandbox only in shared mode.
  """
  use ExUnit.Case, async: false

  import Alternera.PipelineExecutionHelpers, only: [await_exchange_row: 1]
  import Alternera.PipelineFactory, only: [insert_pipeline: 1]

  alias Alternera.H2TestClient
  alias Alternera.Pipelines
  alias Alternera.Proxy.Streaming.H1PoolForwarder
  alias Alternera.TrafficRepo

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
    Alternera.TestHelpers.checkout_proxy_repos!()

    tenant =
      Alternera.TestHelpers.create_tenant()
      |> Ash.Changeset.for_update(:update, %{body_transformations_enabled: true},
        authorize?: false
      )
      |> Ash.update!(authorize?: false)

    Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    # The metrics' two events, as the exchange emits them.
    test_pid = self()
    handler = "pipeline-phase-time-#{System.unique_integer([:positive])}"

    :telemetry.attach_many(
      handler,
      [
        [:alternera, :pipelines, :exchange],
        [:alternera, :pipelines, :execution, :written]
      ],
      fn event, measurements, metadata, _config ->
        if metadata.tenant_id == tenant.id, do: send(test_pid, {event, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    pipeline =
      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "every phase",
        host_pattern: "127.0.0.1",
        enabled: true,
        priority: 10,
        continue: true,
        conditions: [],
        # The no-op regex keeps each body held: an append alone streams
        # (`Runner.plan_body/4`), and a streamed body has no phase span.
        request_transformations: [
          %{"type" => "body", "action" => "append", "value" => " (sent)"},
          %{
            "type" => "body",
            "action" => "regex_replace",
            "pattern" => "(?!)",
            "replacement" => ""
          }
        ],
        response_transformations: [
          %{"type" => "headers", "set" => %{"X-Seen" => "1"}},
          %{"type" => "body", "action" => "prepend", "value" => "seen "},
          %{
            "type" => "body",
            "action" => "regex_replace",
            "pattern" => "(?!)",
            "replacement" => ""
          }
        ]
      })

    Pipelines.Engine.clear_cache(tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)

    {:ok,
     tenant: tenant,
     pipeline: pipeline,
     upstream_port: H2TestClient.start_bandit({AnswerPlug, []})}
  end

  @tag timeout: 15_000
  test "HTTP/1.1: the held phases count whole", ctx do
    assert h1_post(ctx.tenant, ctx.upstream_port, "order") =~ "seen from upstream"
    assert_phases_counted(ctx.tenant.id)
    assert_metrics_events(ctx)
  end

  @tag timeout: 15_000
  test "HTTP/2: the held phases count whole", ctx do
    conn = H2TestClient.connect(ctx.tenant.id, auth_info: %{})

    conn =
      H2TestClient.send_request(
        conn,
        1,
        H2TestClient.post_headers("127.0.0.1:#{ctx.upstream_port}", "/orders"),
        "order"
      )

    {_conn, "200", body, _headers} = H2TestClient.read_response(conn, 1)
    assert body == "seen from upstream"
    assert_phases_counted(ctx.tenant.id)
    assert_metrics_events(ctx)
  end

  defp assert_phases_counted(tenant_id) do
    time = await_pipeline_time(tenant_id)
    steps = step_time(await_execution_summary(tenant_id))

    assert steps.request_body > 0 and steps.response > 0 and steps.response_body > 0
    assert time["request"] > steps.request + steps.request_body
    assert time["response"] > steps.response + steps.response_body
  end

  # The exchange's cost goes to the metrics as the row has it, with the
  # pipeline's own share, and its execution row counts once it is written.
  defp assert_metrics_events(ctx) do
    time = await_pipeline_time(ctx.tenant.id)
    pipeline_id = ctx.pipeline.id

    assert_receive {[:alternera, :pipelines, :exchange], measurements,
                    %{pipelines: [%{id: ^pipeline_id, failed?: false} = cost]}}

    assert measurements == %{
             match_us: time["match"],
             request_us: time["request"],
             response_us: time["response"],
             outbound_us: time["outbound"],
             reductions: time["reductions"],
             outside: if(time["outside"], do: 1, else: 0)
           }

    assert cost.request_us > 0 and cost.response_us > 0
    assert cost.response_us < time["response"]
    # One pipeline applied: its steps' reductions are the exchange's.
    assert time["reductions"] > 0
    assert cost.reductions == time["reductions"]

    assert_receive {[:alternera, :pipelines, :execution, :written], %{count: 1},
                    %{pipeline_id: ^pipeline_id}},
                   2_000
  end

  defp h1_post(tenant, upstream_port, body) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    parent = self()
    ref = make_ref()

    spawn_link(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 5_000)
      :gen_tcp.close(listener)
      :ok = :gen_tcp.controlling_process(sock, parent)
      send(parent, {ref, sock})
    end)

    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    inbound =
      receive do
        {^ref, sock} -> sock
      after
        2_000 -> raise "inbound accept timeout"
      end

    task =
      Task.async(fn ->
        H1PoolForwarder.handle_connection(inbound, tenant_id: tenant.id, upstream_scheme: :http)
      end)

    :ok =
      :gen_tcp.send(
        client,
        "POST /orders HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\n" <>
          "Content-Type: text/plain\r\nContent-Length: #{byte_size(body)}\r\n" <>
          "Connection: close\r\n\r\n" <> body
      )

    response = recv_all(client)
    Task.await(task, 5_000)
    response
  end

  defp recv_all(sock, acc \\ <<>>) do
    case :gen_tcp.recv(sock, 0, 2_000) do
      {:ok, bytes} -> recv_all(sock, acc <> bytes)
      {:error, _} -> acc
    end
  end

  # Each phase's steps' own time, from the execution's step list as it is
  # stored (`Pipelines.StepOutcomes.step_time/1` over the decoded form).
  defp step_time(%{"steps" => steps}) do
    zero = %{request: 0, request_body: 0, response: 0, response_body: 0}
    Enum.reduce(steps, zero, &entry_time/2)
  end

  defp entry_time(%{} = entry, acc) do
    acc =
      case entry do
        %{"phase" => phase, "time_us" => us} when is_integer(us) ->
          Map.update!(acc, String.to_existing_atom(phase), &(&1 + us))

        _entry ->
          acc
      end

    Enum.reduce(~w(request_body response response_body), acc, fn phase, acc ->
      case Map.get(entry, phase) do
        %{} = later -> entry_time(later, acc)
        _none -> acc
      end
    end)
  end

  defp await_pipeline_time(tenant_id, attempts \\ 150) do
    result =
      TrafficRepo.query(
        "SELECT metadata FROM http_exchanges WHERE tenant_id = $1 LIMIT 1",
        [Ecto.UUID.dump!(tenant_id)]
      )

    case result do
      {:ok, %{rows: [[%{"pipeline_time" => time}]]}} ->
        time

      _ when attempts > 0 ->
        Process.sleep(20)
        await_pipeline_time(tenant_id, attempts - 1)

      other ->
        flunk("no recorded exchange with a pipeline time: #{inspect(other)}")
    end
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
end
