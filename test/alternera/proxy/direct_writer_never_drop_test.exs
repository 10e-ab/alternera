defmodule Alternera.Proxy.DirectWriterNeverDropTest do
  @moduledoc """
  Never-drop (docs/design/WS_RECORDER_DROP_RETHINK.md) for the two recording writers
  that have no buffer table behind them.

  `TestExecutionRecorder.create/1` is reached directly by four call sites that
  bypass `TestExecutionBuffer`, and `Pipelines.Engine.save_pipeline_executions/3`
  runs inside an unlinked `Task`. Both used to end in a bare `insert_all`: a
  pool `queue_timeout` raised, and the rows went with it — in the pipeline-execution
  case taking the whole Task down. Both now retry through
  `RecordingRetry.insert_with_retry/3`, whose ladder is covered in
  `RecordingRetryTest`; what is pinned here is that these two writers use it,
  and that a row that still cannot be written is reported rather than dropped.
  """
  use Alternera.DataCase, async: false

  @moduletag :use_traffic_repo

  import ExUnit.CaptureLog
  import Ecto.Query
  import Alternera.TestHelpers, only: [create_tenant: 1, assert_eventually: 2]

  alias Alternera.FlakyTrafficRepo
  alias Alternera.PipelineFactory
  alias Alternera.Pipelines
  alias Alternera.Proxy.RecordingRetry
  alias Alternera.Testing.TestExecutionRecorder
  alias Alternera.TrafficRepo

  setup do
    # The test env runs at `level: :none`, so nothing would reach capture_log.
    # Module-scoped so other files keep their own level. RecordingRetry is in
    # the list because the lost-row lines are emitted from there now, not from
    # the writer that called it.
    for mod <- [RecordingRetry, TestExecutionRecorder, Pipelines.Engine] do
      Logger.put_module_level(mod, :warning)
    end

    on_exit(fn ->
      for mod <- [RecordingRetry, TestExecutionRecorder, Pipelines.Engine] do
        Logger.delete_module_level(mod)
      end
    end)

    %{tenant: create_tenant(%{})}
  end

  describe "TestExecutionRecorder.create/1" do
    setup do
      # test_executions carries no foreign keys — they were dropped when the
      # table was partitioned, leaving NOT NULL and a (tenant_id, id) primary
      # key. So these ids need no parent rows, which keeps the test off both
      # the sandboxed-tenant/TrafficRepo cross-pool problem and any partition
      # another test is managing. Same shape stream_buffer_freshness_test uses.
      %{tenant_id: Ecto.UUID.generate(), test_id: Ecto.UUID.generate()}
    end

    test "records an execution and returns its id", ctx do
      assert {:ok, id} = TestExecutionRecorder.create(execution_attrs(ctx))
      assert test_execution_count(id) == 1
    end

    test "a caller on a path proven safe to sleep on can opt into the ladder", ctx do
      # The default is no retry: every current caller is either inline on a
      # connection process or inside ExchangeBuffer's flush loop. The option
      # stays for a future caller that is neither.
      assert {:ok, id} = TestExecutionRecorder.create(execution_attrs(ctx), backoffs: [0, 0])
      assert test_execution_count(id) == 1
    end

    test "a poison row is reported as lost instead of retried forever", ctx do
      log =
        capture_log(fn ->
          # A text column that is not valid UTF-8: the server refuses it on
          # every attempt, and only a jsonb field is mended
          # (`Representable`), so no retry could change the outcome.
          attrs = execution_attrs(ctx, %{failure_reason: "broken\x85"})

          assert {:error, %Postgrex.Error{postgres: %{pg_code: "22021"}}} =
                   TestExecutionRecorder.create(attrs)
        end)

      assert log =~ "test execution insert was permanently rejected"
      assert log =~ "not recorded"
    end

    test "bytes a jsonb column cannot hold are recorded escaped", ctx do
      # F8's shape (docs/CONFORMANCE_FINDINGS.md): the JSON encoder raises
      # client-side. It cost the row before.
      attrs = execution_attrs(ctx, %{assertion_results: %{"broken\x85" => "caf\xE9"}})

      assert {:ok, id} = TestExecutionRecorder.create(attrs)
      assert test_execution_count(id) == 1
    end

    test "a record that cannot even be built is reported, not raised", ctx do
      log =
        capture_log(fn ->
          attrs = execution_attrs(ctx, %{test_id: "not-a-uuid"})

          assert {:error, _} = TestExecutionRecorder.create(attrs)
        end)

      assert log =~ "Failed to build test execution record"
    end
  end

  describe "Pipelines.Engine.save_pipeline_executions/3" do
    setup %{tenant: tenant} do
      pipeline = PipelineFactory.insert_pipeline(%{tenant_id: tenant.id})
      %{pipeline: pipeline, exchange_id: insert_exchange!(tenant.id)}
    end

    test "records the executions and broadcasts them", ctx do
      stream_type = Alternera.StreamTypes.pipeline_executions(ctx.tenant.id)
      Alternera.StreamBuffer.subscribe([stream_type], self(), [])
      on_exit(fn -> Alternera.StreamBuffer.unsubscribe(self()) end)

      Pipelines.Engine.save_pipeline_executions(
        [matching_pipeline(ctx.pipeline)],
        ctx.exchange_id,
        ctx.tenant.id
      )

      assert_eventually(fn -> assert pipeline_execution_count(ctx.exchange_id) == 1 end,
        timeout: 5_000
      )

      assert_receive {:stream_batch, ^stream_type, batch}, 3_000
      assert Enum.any?(batch.messages, &match?({:pipeline_execution, _}, &1))
    end

    test "a transient failure is retried, and the rows still land", ctx do
      with_flaky_traffic_repo(2)

      Pipelines.Engine.save_pipeline_executions(
        [matching_pipeline(ctx.pipeline)],
        ctx.exchange_id,
        ctx.tenant.id
      )

      # Two pool failures, then the delegate — the shape that used to raise
      # through the Task and take the rows with it.
      assert_eventually(fn -> assert pipeline_execution_count(ctx.exchange_id) == 1 end,
        timeout: 5_000
      )

      assert FlakyTrafficRepo.attempts() == 3
    end

    test "rows that can never be written are reported as lost", ctx do
      # A text column, which nothing mends; a jsonb one would be escaped.
      poison = matching_pipeline(ctx.pipeline, %{error_message: "broken\x85"})

      log =
        capture_log(fn ->
          {:ok, pid} =
            Pipelines.Engine.save_pipeline_executions([poison], ctx.exchange_id, ctx.tenant.id)

          # save_pipeline_executions/3 hands back its Task, and the lost-row log is
          # that Task's last act before it exits — so await the exit instead of
          # sleeping a guess at how long it needs.
          ref = Process.monitor(pid)
          assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000
        end)

      assert log =~ "pipeline executions for exchange"
      assert log =~ "was permanently rejected"
      assert log =~ "not recorded"
      assert pipeline_execution_count(ctx.exchange_id) == 0
    end
  end

  ## ── helpers ─────────────────────────────────────────────────────────────

  # Point the `:traffic_repo` indirection at a repo that fails `failures` times
  # before delegating. The Task-spawned writer resolves the repo through that
  # app env, which is the only seam a test has into it.
  defp with_flaky_traffic_repo(failures) do
    previous = Application.get_env(:alternera, :traffic_repo)
    previous_retry = Application.get_env(:alternera, :recording_retry, [])

    {:ok, _agent} = Agent.start_link(fn -> 0 end, name: FlakyTrafficRepo)
    FlakyTrafficRepo.fail_next(failures)
    Application.put_env(:alternera, :traffic_repo, FlakyTrafficRepo)

    # Pin the ladder this test needs rather than inheriting whatever
    # config/test.exs carries — zero-sleep, since what is under test is that
    # the retries happen at all, not how long they wait.
    Application.put_env(
      :alternera,
      :recording_retry,
      Keyword.put(previous_retry, :direct_backoffs_ms, [0, 0, 0])
    )

    on_exit(fn ->
      Application.put_env(:alternera, :traffic_repo, previous)
      Application.put_env(:alternera, :recording_retry, previous_retry)
      # :persistent_term outlives the test — leaving the budget set would hand
      # the next user of this repo two unexplained pool failures.
      FlakyTrafficRepo.reset()
    end)
  end

  defp matching_pipeline(pipeline, execution_overrides \\ %{}) do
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
        execution_overrides
      )

    %{id: pipeline.id, execution_data: execution_data}
  end

  defp execution_attrs(ctx, overrides \\ %{}) do
    Map.merge(
      %{
        tenant_id: ctx.tenant_id,
        test_id: ctx.test_id,
        execution_type: :spy,
        execution_result: :passed,
        match_type: :exact
      },
      overrides
    )
  end

  # An exchange row for the pipeline executions to reference — the FK is enforced,
  # and it must land on the same connection the executions are written through.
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

    {1, _} = pipeline_execution_repo().insert_all("http_exchanges", [record])
    id
  end

  # Pipeline executions are written through the `:traffic_repo` indirection, which
  # the test env points at the main Repo so the Task's write lands on a
  # sandboxed connection — a different pool from TrafficRepo, so the rows have
  # to be read back from where they were actually written.
  defp pipeline_execution_repo do
    case Application.get_env(:alternera, :traffic_repo, TrafficRepo) do
      FlakyTrafficRepo -> Alternera.Repo
      repo -> repo
    end
  end

  defp pipeline_execution_count(exchange_id) do
    pipeline_execution_repo().one(
      from(r in "pipeline_executions",
        where: r.exchange_id == type(^exchange_id, :binary_id),
        select: count()
      )
    )
  end

  defp test_execution_count(id) do
    TrafficRepo.one(
      from(e in "test_executions", where: e.id == type(^id, :binary_id), select: count())
    )
  end
end
