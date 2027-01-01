defmodule Alternera.Pipelines.ExecutionBufferTest do
  @moduledoc """
  `Pipelines.ExecutionBuffer` writes pipeline executions in batches across
  exchanges, as `ExchangeBuffer` writes the exchanges: records are queued
  built, leave the table only when durable or quarantined, are broadcast
  once durable, and are drained on a parent's `:shutdown`.
  """
  # async: false — runs the node-wide ExecutionBuffer (its named process and
  # ETS table) and attaches a global :telemetry handler.
  use Alternera.DataCase, async: false

  @moduletag :use_traffic_repo

  import ExUnit.CaptureLog
  import Ecto.Query
  import Alternera.TestHelpers, only: [create_tenant: 1, assert_eventually: 2]

  alias Alternera.PipelineFactory
  alias Alternera.Pipelines.Engine
  alias Alternera.Pipelines.ExecutionBuffer
  alias Alternera.Proxy.RecordingRetry

  @table :pipeline_execution_buffer
  @plan_id "0192f3a0-0000-7000-8000-0000000000bb"

  setup do
    for mod <- [RecordingRetry, ExecutionBuffer], do: Logger.put_module_level(mod, :warning)

    on_exit(fn ->
      for mod <- [RecordingRetry, ExecutionBuffer], do: Logger.delete_module_level(mod)
    end)

    # Passes only when the test asks (`flush/0`), so what one pass writes is known.
    Process.flag(:trap_exit, true)
    {:ok, pid} = ExecutionBuffer.start_link(flush_interval_ms: 60_000)
    # Linked to the test, which it outlives by trapping: it may already be gone.
    on_exit(fn ->
      try do
        GenServer.stop(pid)
      catch
        :exit, _gone -> :ok
      end
    end)

    tenant = create_tenant(%{})
    pipeline = PipelineFactory.insert_pipeline(%{tenant_id: tenant.id})
    %{tenant: tenant, pipeline: pipeline, buffer: pid}
  end

  test "one pass writes the executions of many exchanges in one insert, then broadcasts each",
       ctx do
    stream_type = Alternera.StreamTypes.pipeline_executions(ctx.tenant.id)
    Alternera.StreamBuffer.subscribe([stream_type], self(), [])
    on_exit(fn -> Alternera.StreamBuffer.unsubscribe(self()) end)
    attach_insert_telemetry()

    exchanges = for _ <- 1..3, do: insert_exchange!(ctx.tenant.id)

    for exchange_id <- exchanges do
      rows = [matching_pipeline(ctx.pipeline), matching_pipeline(ctx.pipeline)]

      await_task(Engine.save_pipeline_executions(rows, exchange_id, ctx.tenant.id))
    end

    assert queued(exchanges) == 6
    assert {:ok, flushed} = ExecutionBuffer.flush()
    assert flushed >= 6

    # One insert carried every exchange's rows (the batch holds 100).
    assert_received {:insert, %{count: count}}
    assert count >= 6
    refute_received {:insert, _}
    assert queued(exchanges) == 0
    for exchange_id <- exchanges, do: assert(execution_count(exchange_id) == 2)

    assert_receive {:stream_batch, ^stream_type, batch}, 3_000
    assert Enum.count(batch.messages, &match?({:pipeline_execution, _}, &1)) == 6
  end

  test "a poison row is quarantined and its batchmates land", ctx do
    attach_written_telemetry(ctx.tenant.id)
    exchange_id = insert_exchange!(ctx.tenant.id)

    good = matching_pipeline(ctx.pipeline)
    # A text column that is not valid UTF-8: the server refuses it on every
    # attempt. (A jsonb field with such a byte is mended and recorded.)
    poison = matching_pipeline(ctx.pipeline, %{error_message: "broken\x85"})

    log =
      capture_log(fn ->
        await_task(Engine.save_pipeline_executions([good, poison], exchange_id, ctx.tenant.id))

        assert {:ok, _flushed} = ExecutionBuffer.flush()
      end)

    assert log =~ "salvaging row-by-row"
    assert execution_count(exchange_id) == 1
    assert queued([exchange_id]) == 0

    # The metrics count the row that landed, and not the one that did not.
    pipeline_id = ctx.pipeline.id
    assert_received {:written, %{pipeline_id: ^pipeline_id}}
    refute_received {:written, _}
  end

  test "a row with bytes jsonb cannot hold lands on the first flush, escaped", ctx do
    exchange_id = insert_exchange!(ctx.tenant.id)

    rows = [
      matching_pipeline(ctx.pipeline),
      matching_pipeline(ctx.pipeline, %{summary: %{"broken\x85" => "caf\xE9"}})
    ]

    await_task(Engine.save_pipeline_executions(rows, exchange_id, ctx.tenant.id))
    assert {:ok, _flushed} = ExecutionBuffer.flush()

    assert execution_count(exchange_id) == 2
    assert queued([exchange_id]) == 0
  end

  # The loop is `RecordingFlusher`'s, whose own tests run it with the exchange
  # buffer: this one is that the executions are on it.
  test "executions that arrive behind a slow chunk are written while it runs", ctx do
    GenServer.stop(ctx.buffer)
    test_pid = self()
    id = "execution-buffer-slow-#{System.unique_integer([:positive])}"
    first? = :atomics.new(1, [])

    :telemetry.attach(
      id,
      [:alternera, :pipeline_execution_buffer, :insert],
      fn _event, _measurements, _meta, _ ->
        if :atomics.add_get(first?, 1, 1) == 1 do
          send(test_pid, {:stopped, self()})
          receive do: (:go_on -> :ok)
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)

    {:ok, pid} =
      ExecutionBuffer.start_link(flush_interval_ms: 10, flush_batch_size: 1, flush_concurrency: 2)

    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)

    save = fn ->
      exchange_id = insert_exchange!(ctx.tenant.id)
      records = [matching_pipeline(ctx.pipeline)]
      await_task(Engine.save_pipeline_executions(records, exchange_id, ctx.tenant.id))
      exchange_id
    end

    save.()
    assert_receive {:stopped, task}, 5_000

    rest = for _ <- 1..3, do: save.()

    assert_eventually(fn -> assert Enum.map(rest, &execution_count/1) == [1, 1, 1] end,
      timeout: 5_000
    )

    assert Process.alive?(task), "the slow chunk ended before the others were written"
    send(task, :go_on)
    GenServer.stop(pid)
  end

  test "a parent's :shutdown drains the table before the buffer exits", ctx do
    exchange_id = insert_exchange!(ctx.tenant.id)

    await_task(
      Engine.save_pipeline_executions(
        [matching_pipeline(ctx.pipeline)],
        exchange_id,
        ctx.tenant.id
      )
    )

    pid = ctx.buffer
    Process.exit(pid, :shutdown)
    assert_receive {:EXIT, ^pid, :shutdown}, 5_000

    assert execution_count(exchange_id) == 1
  end

  test "a row in another shape is quarantined, not retried for good", ctx do
    exchange_id = insert_exchange!(ctx.tenant.id)
    stale = make_ref()
    :ets.insert(@table, {stale, {%{}, DateTime.utc_now()}})

    await_task(
      Engine.save_pipeline_executions(
        [matching_pipeline(ctx.pipeline)],
        exchange_id,
        ctx.tenant.id
      )
    )

    log = capture_log(fn -> assert {:ok, _flushed} = ExecutionBuffer.flush() end)

    assert log =~ "QUARANTINED"
    assert :ets.lookup(@table, stale) == []
    assert execution_count(exchange_id) == 1
  end

  # ExchangeBuffer's path: built in its chunk task, queued from its flusher.
  test "records built already are queued in the caller", ctx do
    exchange_id = insert_exchange!(ctx.tenant.id)

    records =
      Engine.build_execution_records(
        [matching_pipeline(ctx.pipeline)],
        exchange_id,
        ctx.tenant.id
      )

    assert {:ok, :buffered} = Engine.save_execution_records(records, exchange_id)
    assert queued([exchange_id]) == 1
    assert {:ok, _flushed} = ExecutionBuffer.flush()
    assert execution_count(exchange_id) == 1
  end

  test "without the buffer the executions go out from a task of their own", ctx do
    GenServer.stop(ctx.buffer)
    refute ExecutionBuffer.available?()

    exchange_id = insert_exchange!(ctx.tenant.id)

    assert {:ok, task} =
             Engine.save_pipeline_executions(
               [matching_pipeline(ctx.pipeline)],
               exchange_id,
               ctx.tenant.id
             )

    ref = Process.monitor(task)
    assert_receive {:DOWN, ^ref, :process, ^task, _reason}, 5_000
    assert execution_count(exchange_id) == 1
  end

  # A variable one pipeline wrote from a redacted response header is
  # redacted in another pipeline's execution too, which is why an exchange's
  # records are built together and queued built.
  test "records are built together per exchange: a header variable is redacted in each",
       ctx do
    tenant =
      ctx.tenant
      |> Ash.Changeset.for_update(:update, %{redaction_enabled: true, redact_headers: ["secret"]},
        authorize?: false
      )
      |> Ash.update!(authorize?: false)

    Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    marked =
      matching_pipeline(ctx.pipeline, %{
        summary: %{steps: [%{summary: %{header_vars: %{"cookie_var" => "secret"}}}]}
      })

    other =
      matching_pipeline(ctx.pipeline, %{summary: %{steps: [%{vars: %{"cookie_var" => "c=1"}}]}})

    [_marked, recorded] =
      Engine.build_execution_records([marked, other], Uniq.UUID.uuid7(), tenant.id)

    assert [%{vars: %{"cookie_var" => redacted}}] = recorded.summary.steps
    assert redacted == Alternera.DataRedactor.redacted_value()
  end

  # The row carries its steps' reductions in all, every phase's and the
  # pipelines a step called; a row whose steps counted none carries nil.
  test "a record carries its steps' reductions", ctx do
    exchange_id = insert_exchange!(ctx.tenant.id)

    counted =
      matching_pipeline(ctx.pipeline, %{
        summary: %{
          steps: [
            %{phase: :request, reductions: 1_000, response: %{phase: :response, reductions: 20}},
            %{phase: :request, reductions: 0, calls: [%{phase: :request, reductions: 300}]}
          ]
        }
      })

    [record, empty] =
      Engine.build_execution_records(
        [counted, matching_pipeline(ctx.pipeline)],
        exchange_id,
        ctx.tenant.id
      )

    assert record.reductions == 1_320
    assert empty.reductions == nil

    assert {:ok, :buffered} = Engine.save_execution_records([record], exchange_id)
    assert {:ok, _flushed} = ExecutionBuffer.flush()

    assert Engine.traffic_repo().one(
             from(r in "pipeline_executions",
               where: r.exchange_id == type(^exchange_id, :binary_id),
               select: r.reductions
             )
           ) == 1_320
  end

  # The row carries its steps' own time, every phase's and the pipelines a
  # step called, and the exchange's outcome the writer puts on it
  # (`PipelineHook.put_exchange_outcome/2`), its client and usage plan
  # included; a terminated exchange has no response time worth charting.
  test "a record carries its steps' time and the exchange's outcome", ctx do
    alias Alternera.Proxy.Interceptors.PipelineHook

    exchange_id = insert_exchange!(ctx.tenant.id)

    timed =
      matching_pipeline(ctx.pipeline, %{
        summary: %{
          steps: [
            %{phase: :request, time_us: 100, response: %{phase: :response, time_us: 20}},
            %{phase: :request, time_us: 5, calls: [%{phase: :request, time_us: 300}]}
          ]
        }
      })

    [record, empty] =
      [timed, matching_pipeline(ctx.pipeline)]
      |> Engine.build_execution_records(exchange_id, ctx.tenant.id)
      |> PipelineHook.put_exchange_outcome(%{
        response_time_us: 4_200,
        status_code: 503,
        client_ref: "client:0192f3a0-0000-7000-8000-000000000001",
        client_name: "Partner A",
        usage_plan_id: @plan_id
      })

    assert record.step_time_us == 425
    assert empty.step_time_us == nil
    assert %{response_time_us: 4_200, status_code: 503, client_name: "Partner A"} = record

    # An anonymous exchange's rows carry no client.
    assert %{client_ref: nil, client_name: nil, usage_plan_id: nil} =
             PipelineHook.exchange_outcome(%{status_code: 200})

    assert %{response_time_us: nil, status_code: 200} =
             PipelineHook.exchange_outcome(%{
               response_time_us: 9,
               status_code: 200,
               termination: :client_aborted
             })

    assert {:ok, :buffered} = Engine.save_execution_records([record], exchange_id)
    assert {:ok, _flushed} = ExecutionBuffer.flush()

    assert Engine.traffic_repo().one(
             from(r in "pipeline_executions",
               where: r.exchange_id == type(^exchange_id, :binary_id),
               select:
                 {r.step_time_us, r.response_time_us, r.status_code, r.client_ref, r.client_name,
                  type(r.usage_plan_id, Ecto.UUID)}
             )
           ) ==
             {425, 4_200, 503, "client:0192f3a0-0000-7000-8000-000000000001", "Partner A",
              @plan_id}
  end

  # A Configuration step's redaction lists reach the execution records
  # through the exchange's scope, with the tenant's redaction off.
  test "records are redacted with the exchange's scope", ctx do
    pipeline =
      matching_pipeline(ctx.pipeline, %{
        summary: %{
          steps: [%{vars: %{"x-api-key" => "k1"}, url: "https://a.test/?sig=s1&q=1"}]
        }
      })

    scope =
      Alternera.DataRedactor.scope(ctx.tenant.id, %{
        redact_headers: ["x-api-key"],
        redact_query_params: ["sig"]
      })

    [record] = Engine.build_execution_records([pipeline], Uniq.UUID.uuid7(), ctx.tenant.id, scope)

    assert [%{vars: %{"x-api-key" => redacted}, url: url}] = record.summary.steps
    assert redacted == Alternera.DataRedactor.redacted_value()
    refute url =~ "s1"
    assert url =~ "q=1"

    # Without the scope, the tenant's settings alone (off here).
    [plain] = Engine.build_execution_records([pipeline], Uniq.UUID.uuid7(), ctx.tenant.id)
    assert [%{vars: %{"x-api-key" => "k1"}}] = plain.summary.steps
  end

  # The records are built in a task of their own (the caller may be a
  # connection process), which queues them on the buffer before it exits.
  # A task that finished before the monitor was set reads as `:noproc`
  # (CI, 2026-10-15); what it queued is asserted after.
  defp await_task({:ok, task}) do
    ref = Process.monitor(task)
    assert_receive {:DOWN, ^ref, :process, ^task, reason}, 5_000
    assert reason in [:normal, :noproc]
  end

  # The table is the node's: a task another test started can queue into it
  # while this one runs, so count only these exchanges' rows.
  defp queued(exchange_ids) do
    ids = MapSet.new(exchange_ids, &Ecto.UUID.dump!/1)

    @table
    |> :ets.tab2list()
    |> Enum.count(fn {_id, {record, _at, _mono}} -> MapSet.member?(ids, record.exchange_id) end)
  end

  # `Pipelines.Engine.execution_written/1`, once per durable row.
  defp attach_written_telemetry(tenant_id) do
    test_pid = self()
    id = "execution-buffer-written-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      id,
      [:alternera, :pipelines, :execution, :written],
      fn _event, _measurements, meta, _ ->
        if meta.tenant_id == tenant_id, do: send(test_pid, {:written, meta})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  defp attach_insert_telemetry do
    test_pid = self()
    id = "execution-buffer-test-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      id,
      [:alternera, :pipeline_execution_buffer, :insert],
      fn _event, measurements, _meta, _ -> send(test_pid, {:insert, measurements}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  defp matching_pipeline(pipeline, overrides \\ %{}) do
    execution_data =
      Map.merge(
        %{
          pipeline_id: pipeline.id,
          request_id: "req-#{System.unique_integer([:positive])}",
          method: "GET",
          original_url: "https://api.example.com/x",
          transformed_url: "https://backend.example.com/x",
          conditions_matched: true,
          summary: %{},
          execution_time_us: 42,
          success: true,
          error_message: nil
        },
        overrides
      )

    %{id: pipeline.id, execution_data: execution_data}
  end

  # The executions reference their exchange, so it must exist on the
  # connection they are written through (`Engine.traffic_repo/0`).
  defp insert_exchange!(tenant_id) do
    id = Uniq.UUID.uuid7()
    now = DateTime.utc_now()

    record = %{
      id: Ecto.UUID.dump!(id),
      tenant_id: Ecto.UUID.dump!(tenant_id),
      method: "GET",
      url: "https://api.example.com/x",
      status_code: 200,
      request_headers: %{},
      response_headers: %{},
      query_params: %{},
      requested_at: now,
      responded_at: now,
      created_at: now,
      direction: "forward"
    }

    {1, _} = Engine.traffic_repo().insert_all("http_exchanges", [record])
    id
  end

  defp execution_count(exchange_id) do
    Engine.traffic_repo().one(
      from(r in "pipeline_executions",
        where: r.exchange_id == type(^exchange_id, :binary_id),
        select: count()
      )
    )
  end
end
