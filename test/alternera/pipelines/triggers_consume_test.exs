defmodule Alternera.Pipelines.TriggersConsumeTest do
  @moduledoc """
  Source triggers (`Pipelines.Trigger` with `mode: :source`): what a
  save refuses, an export and import that keep the source, the share of a
  spread consumer, and the consumer's counters in the trigger's state.

  The source is `"memory_queue"`, the test plugin `config/test.exs` names
  (`Alternera.MemoryQueuePlugin`, over `Plugin.Test.MemorySource`).

  async: false — the state is written with raw upserts outside the
  sandbox's ownership of an Ash transaction, as `TriggersTest` does.
  """
  use ExUnit.Case, async: false

  import Alternera.PipelineFactory, only: [insert_pipeline: 1]
  import Alternera.TestHelpers

  alias Alternera.ExportImport.Exporter
  alias Alternera.Monitoring.SystemNotifications
  alias Alternera.Pipelines.Trigger
  alias Alternera.Pipelines.Triggers
  alias Alternera.Pipelines.Triggers.Consumer
  alias Alternera.Pipelines.Triggers.Coordinator
  alias Alternera.Pipelines.Triggers.Lease
  alias Alternera.Pipelines.Triggers.Runner
  alias Alternera.Pipelines.Triggers.Settler
  alias Alternera.Pipelines.Triggers.State
  alias Alternera.Pipelines.Triggers.Transfer
  alias Alternera.Pipelines.Triggers.Unit
  alias Alternera.Pipelines.TriggerState
  alias Alternera.Plugin.Test.MemorySource
  alias Alternera.Repo

  @moduletag timeout: 60_000

  defmodule HeldCall do
    @moduledoc false
    # The forward call of a consumer's runs: each tells the test which
    # message it runs and waits for the status the test answers it with.
    @behaviour Alternera.Proxy.ForwardCall

    @impl true
    def request(call, _opts) do
      send(:consume_test, {:run, call.url |> String.split("/") |> List.last(), self()})

      receive do
        {:answer, status} ->
          {:ok, %{status: status, headers: [], body: "", exchange_id: Uniq.UUID.uuid7()}}
      after
        20_000 -> {:error, "timeout", "the test never answered"}
      end
    end
  end

  setup do
    checkout_proxy_repos!()
    tenant = create_tenant()
    user = create_proxy_user(tenant, %{pipelines_may_act_as: true})
    %{tenant: tenant, user: user}
  end

  defp pipeline(ctx, attrs \\ %{}) do
    insert_pipeline(
      Map.merge(
        %{
          tenant_id: ctx.tenant.id,
          name: "work #{System.unique_integer([:positive])}",
          host_pattern: "queue.invalid",
          enabled: true,
          private: true,
          before: [],
          implementation: [
            %{"id" => "return", "plugin" => "return", "settings" => %{"value" => "ok"}}
          ],
          after: []
        },
        attrs
      )
    )
  end

  defp consumer(ctx, pipeline, attrs \\ %{}) do
    Trigger
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: ctx.tenant.id,
          name: "c#{System.unique_integer([:positive])}",
          pipeline_id: pipeline.id,
          proxy_user_id: ctx.user.id,
          mode: :source,
          source: "memory_queue",
          source_settings: %{"queue" => "orders"}
        },
        attrs
      ),
      authorize?: false
    )
    |> Ash.create(authorize?: false)
  end

  defp error_text({:error, %{errors: errors}}),
    do: Enum.map_join(errors, "; ", &Exception.message/1)

  describe "a source trigger's save" do
    test "passes with a source, its settings and a pipeline that declares nothing", ctx do
      assert {:ok, trigger} = consumer(ctx, pipeline(ctx), %{placement: :spread})
      assert trigger.mode == :source
      assert trigger.source == "memory_queue"
      assert trigger.source_settings == %{"queue" => "orders"}
      assert trigger.retry_base_ms == 5_000
      assert trigger.retry_max_ms == 900_000
    end

    test "passes with a pipeline that declares a json message, required or not", ctx do
      params = [
        %{"name" => "message", "type" => "json", "required" => true},
        %{"name" => "region", "required" => false}
      ]

      assert {:ok, _trigger} = consumer(ctx, pipeline(ctx, %{parameters: params}))
    end

    test "needs a source, and no other mode takes one", ctx do
      work = pipeline(ctx)

      result = consumer(ctx, work, %{source: nil})
      assert error_text(result) =~ "a source trigger needs a source"

      result = consumer(ctx, work, %{mode: :interval, interval_ms: 60_000})
      assert error_text(result) =~ "only a source trigger reads a message source"

      result =
        consumer(ctx, work, %{mode: :continuous, source: nil, source_settings: %{"queue" => "x"}})

      assert error_text(result) =~ "only a source trigger has source settings"
    end

    test "refuses a source that does not exist or settings its plugin refuses", ctx do
      work = pipeline(ctx)

      assert error_text(consumer(ctx, work, %{source: "no-such-plugin"})) =~ "no plugin"

      assert error_text(consumer(ctx, work, %{source: "return"})) =~
               "cannot be a trigger's source"

      assert error_text(consumer(ctx, work, %{source_settings: %{}})) =~
               "Memory queue: queue is required"

      assert error_text(consumer(ctx, work, %{source_settings: %{"queue" => "q", "x" => 1}})) =~
               "not a setting"

      assert error_text(consumer(ctx, work, %{source_settings: %{"queue" => "${request.path}"}})) =~
               "outside any exchange"

      assert error_text(consumer(ctx, work, %{source_settings: %{"queue" => "{{secret.KEY}}"}})) =~
               "secret reference"
    end

    test "refuses a run and its settle that do not fit in the source's hold", ctx do
      result =
        consumer(ctx, pipeline(ctx), %{
          timeout_ms: 60_000,
          source_settings: %{"queue" => "q", "max_hold_ms" => 80_000}
        })

      assert error_text(result) =~ "holds a message for at most 80000 ms"

      assert {:ok, _trigger} =
               consumer(ctx, pipeline(ctx), %{
                 timeout_ms: 50_000,
                 source_settings: %{"queue" => "q", "max_hold_ms" => 80_000}
               })
    end

    test "refuses a batch past the source's batch, or whose hold does not fit", ctx do
      work = pipeline(ctx)

      assert error_text(consumer(ctx, work, %{batch_size: 11})) =~
               "the source receives at most 10 messages a poll; 11 do not fit"

      # 4 messages at 1 at once wait through 4 runs of 50 000 ms: 230 000 ms.
      result =
        consumer(ctx, work, %{
          timeout_ms: 50_000,
          batch_size: 4,
          source_settings: %{"queue" => "q", "max_hold_ms" => 200_000}
        })

      assert error_text(result) =~ "holds a message for at most 200000 ms"
      assert error_text(result) =~ "a hold of 230000 ms"

      # Two at once halve the waves: 2 runs, 130 000 ms.
      assert {:ok, trigger} =
               consumer(ctx, work, %{
                 timeout_ms: 50_000,
                 batch_size: 4,
                 max_parallel: 2,
                 source_settings: %{"queue" => "q", "max_hold_ms" => 200_000}
               })

      assert trigger.batch_size == 4

      # Lowering the parallelism alone is checked too.
      result =
        trigger
        |> Ash.Changeset.for_update(:update, %{max_parallel: 1}, authorize?: false)
        |> Ash.update(authorize?: false)

      assert error_text(result) =~ "a hold of 230000 ms"
    end

    test "an unset batch keeps the hold of one run, and no other mode takes one", ctx do
      work = pipeline(ctx)
      assert {:ok, %{batch_size: nil}} = consumer(ctx, work)

      result =
        consumer(ctx, work, %{
          mode: :continuous,
          source: nil,
          source_settings: %{},
          batch_size: 5
        })

      assert error_text(result) =~ "only a source trigger polls in batches"
    end

    test "refuses a retry cap below its base", ctx do
      result = consumer(ctx, pipeline(ctx), %{retry_base_ms: 10_000, retry_max_ms: 5_000})
      assert error_text(result) =~ "the retry cap is below its base"
    end

    test "refuses a pipeline that cannot take the message, and inputs that set it", ctx do
      declared = pipeline(ctx, %{parameters: [%{"name" => "region", "required" => false}]})
      assert error_text(consumer(ctx, declared)) =~ "declares parameters but no input message"

      text = pipeline(ctx, %{parameters: [%{"name" => "message", "type" => "text"}]})
      assert error_text(consumer(ctx, text)) =~ "input message must be json"

      result = consumer(ctx, pipeline(ctx), %{inputs: %{"message" => "x"}})
      assert error_text(result) =~ "inputs cannot set it"
    end

    test "an interval trigger of a pipeline without a message input is not affected", ctx do
      declared = pipeline(ctx, %{parameters: [%{"name" => "region", "required" => false}]})

      assert {:ok, _trigger} =
               consumer(ctx, declared, %{
                 mode: :interval,
                 interval_ms: 60_000,
                 source: nil,
                 source_settings: %{}
               })
    end
  end

  describe "a consumer" do
    # A runner writes its counts every 2 000 ms and an empty poll of the
    # in-memory queue waits a second: both shorter here, so a test waits on
    # the write or the poll it needs, not on the production pace (a stop
    # also waits out the poll in flight). A test that needs a poll to stay
    # in flight asks for `@long_poll`. The settler gathers a settle with
    # others for 50 ms: not here, so a run that settles does not wait for
    # it (`settles the messages whose runs end together` gathers again).
    @flush_every_ms 25
    @short_poll %{"max_wait_ms" => 20}
    @long_poll %{"max_wait_ms" => 500}

    setup ctx do
      previous = Application.get_env(:alternera, :forward_call)
      previous_flush = Application.get_env(:alternera, :trigger_state_flush_every_ms)
      Application.put_env(:alternera, :forward_call, HeldCall)
      Application.put_env(:alternera, :trigger_state_flush_every_ms, @flush_every_ms)
      Application.put_env(:alternera, :trigger_settle_gather_ms, 0)
      Process.register(self(), :consume_test)

      on_exit(fn ->
        Application.delete_env(:alternera, :trigger_settle_gather_ms)

        if previous_flush,
          do: Application.put_env(:alternera, :trigger_state_flush_every_ms, previous_flush),
          else: Application.delete_env(:alternera, :trigger_state_flush_every_ms)

        if previous,
          do: Application.put_env(:alternera, :forward_call, previous),
          else: Application.delete_env(:alternera, :forward_call)
      end)

      queue = "q#{System.unique_integer([:positive])}"
      {:ok, _agent} = MemorySource.start_queue(queue)
      Map.put(ctx, :queue, queue)
    end

    defp start(ctx, attrs \\ %{}, loops \\ nil) do
      settings =
        %{"queue" => ctx.queue}
        |> Map.merge(@short_poll)
        |> Map.merge(Map.get(attrs, :source_settings, %{}))

      {:ok, trigger} =
        consumer(
          ctx,
          pipeline(ctx),
          Map.merge(
            %{
              record_runs: false,
              placement: :spread,
              max_parallel: 2,
              retry_base_ms: 1_000,
              backoff_base_ms: 100,
              backoff_max_ms: 200
            },
            Map.put(attrs, :source_settings, settings)
          )
        )

      {:ok, pid} = Runner.start_link({trigger, loops || trigger.max_parallel})
      {trigger, pid}
    end

    defp stop(pid) do
      ref = Process.monitor(pid)
      Runner.stop(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 10_000
    end

    defp runner_state(pid), do: :sys.get_state(pid)

    # No run starts but the `running` ones the test already saw: a run only
    # starts from a message the runner holds, so with `running` in flight,
    # `queued` waiting on a slot and no poll in flight, nothing more can
    # start until a run ends (or a timer the caller checks fires). Proved on
    # the runner's state, not by waiting for a run that does not come.
    defp only_running(pid, running, queued \\ 0) do
      state = runner_state(pid)
      assert map_size(state.messages) == running
      assert :queue.len(state.queued) == queued
      assert state.poll == nil
      refute_received {:run, _id, _pid}
      state
    end

    defp stored(trigger_id),
      do:
        Ash.get!(
          TriggerState,
          %{
            trigger_id: trigger_id,
            environment_id: Unit.live_uuid()
          },
          authorize?: false
        )

    defp by_node(trigger_id) do
      case Ash.get(
             TriggerState,
             %{
               trigger_id: trigger_id,
               environment_id: Unit.live_uuid()
             },
             authorize?: false
           ) do
        {:ok, state} -> state.in_row_by_node
        {:error, _none_yet} -> %{}
      end
    end

    defp answer(run, status), do: send(run, {:answer, status})

    defp by_error(trigger_id) do
      case Ash.get(
             TriggerState,
             %{
               trigger_id: trigger_id,
               environment_id: Unit.live_uuid()
             },
             authorize?: false
           ) do
        {:ok, state} -> state.last_consumer_error || ""
        {:error, _none_yet} -> ""
      end
    end

    test "runs each message once, at most max_parallel at once, and acks them", ctx do
      ids = for n <- 1..3, do: MemorySource.push(ctx.queue, ~s({"n": #{n}}))
      {trigger, pid} = start(ctx)

      assert_receive {:run, first, run_a}, 5_000
      assert_receive {:run, second, run_b}, 5_000
      # Both slots full: no poll for the third.
      only_running(pid, 2)

      answer(run_a, 200)
      assert_receive {:run, third, run_c}, 5_000
      answer(run_b, 200)
      answer(run_c, 204)

      assert Enum.sort([first, second, third]) == Enum.sort(ids)
      wait_until(fn -> length(MemorySource.settled(ctx.queue)) == 3 end)
      stop(pid)

      assert Enum.all?(MemorySource.settled(ctx.queue), &match?({_id, :ack}, &1))
      assert MemorySource.pending(ctx.queue) == []

      state = stored(trigger.id)
      assert {state.received, state.acked, state.started, state.done} == {3, 3, 3, 3}
      assert state.polls >= 2
      assert [%{"verdict" => "ack", "message_id" => _id} | _] = state.last_runs
    end

    test "a 500 retries the message after retry_base_ms, doubling on its next delivery", ctx do
      id = MemorySource.push(ctx.queue, "x")
      {trigger, pid} = start(ctx)

      assert_receive {:run, ^id, run}, 5_000
      answer(run, 500)
      wait_until(fn -> MemorySource.settled(ctx.queue) == [{id, {:retry, 1_000}}] end)

      MemorySource.advance(ctx.queue, 1_000)
      assert_receive {:run, ^id, run}, 5_000
      answer(run, 500)
      wait_until(fn -> length(MemorySource.settled(ctx.queue)) == 2 end)
      assert List.last(MemorySource.settled(ctx.queue)) == {id, {:retry, 2_000}}
      stop(pid)

      state = stored(trigger.id)
      assert {state.retried, state.failed} == {2, 2}
      assert [%{"verdict" => "retry", "receive_count" => 2} | _] = state.last_runs
    end

    test "a 422 is counted rejected and settled as a retry, for the queue's redrive", ctx do
      id = MemorySource.push(ctx.queue, "x")
      {trigger, pid} = start(ctx)

      assert_receive {:run, ^id, run}, 5_000
      answer(run, 422)
      wait_until(fn -> MemorySource.settled(ctx.queue) == [{id, {:retry, 1_000}}] end)
      stop(pid)

      assert MemorySource.rejected(ctx.queue) == []
      assert stored(trigger.id).rejected == 1
    end

    test "a pipeline not served fails each message and is logged once", ctx do
      Alternera.LogLevelHelpers.raise_module_level(Runner, :warning)
      {trigger, pid} = start(ctx, %{max_parallel: 3})

      Alternera.Pipelines.Pipeline
      |> Ash.get!(trigger.pipeline_id, authorize?: false, tenant: ctx.tenant.id)
      |> Ash.Changeset.for_update(:update, %{enabled: false}, authorize?: false)
      |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          for n <- 1..3, do: MemorySource.push(ctx.queue, ~s({"n": #{n}}))
          wait_until(fn -> length(MemorySource.settled(ctx.queue)) == 3 end)
          # A forward call tells the test before it waits for an answer
          # that never comes, so a message whose call was made would not
          # be settled.
          refute_received {:run, _id, _pid}
          stop(pid)
        end)

      assert length(String.split(log, "cannot run pipeline #{trigger.pipeline_id}")) == 2
      assert stored(trigger.id).failed == 3
    end

    test "an idle queue is polled and runs nothing", ctx do
      {trigger, pid} = start(ctx, %{idle_delay_ms: 0})
      wait_until(fn -> runner_state(pid).pending.polls >= 1 or stored_polls(trigger.id) >= 1 end)
      assert runner_state(pid).messages == %{}
      refute_received {:run, _id, _pid}
      stop(pid)

      state = stored(trigger.id)
      assert state.polls >= 1
      assert state.empty_polls == state.polls
      assert {state.received, state.started, state.last_runs} == {0, 0, []}
    end

    test "a failing open backs off, notifies, and the first working poll resolves it", ctx do
      MemorySource.fail_next(ctx.queue, :open, "unavailable", "the broker is away")
      {trigger, pid} = start(ctx, %{notify_after_failures: 1})

      wait_until(fn ->
        SystemNotifications.fetch_active(reference(trigger), tenant_id: ctx.tenant.id)
      end)

      id = MemorySource.push(ctx.queue, "x")
      assert_receive {:run, ^id, run}, 5_000
      answer(run, 200)
      wait_until(fn -> MemorySource.settled(ctx.queue) == [{id, :ack}] end)

      assert SystemNotifications.fetch_active(reference(trigger), tenant_id: ctx.tenant.id) ==
               nil

      stop(pid)

      state = stored(trigger.id)
      assert state.last_consumer_error =~ "could not open the source: unavailable"
      assert state.acked == 1
    end

    test "retried runs in a row pause the polls at notify_after_failures; fewer do not", ctx do
      ids = for n <- 1..3, do: MemorySource.push(ctx.queue, "#{n}")

      {trigger, pid} =
        start(ctx, %{
          notify_after_failures: 2,
          max_parallel: 1,
          backoff_base_ms: 60_000,
          backoff_max_ms: 60_000
        })

      assert_receive {:run, first, run}, 5_000
      answer(run, 500)
      # One retried run: the next message runs at once.
      assert_receive {:run, second, run}, 5_000
      answer(run, 500)
      # Two in a row: paused, and the tenant is told. Unpaused, the third
      # would run at once; paused, the next poll waits out the minute.
      wait_until(fn -> match?({_timer, _token, :block}, runner_state(pid).poll_timer) end)
      %{poll_timer: {timer, _token, :block}} = only_running(pid, 0)
      assert Process.read_timer(timer) > 50_000
      assert SystemNotifications.fetch_active(reference(trigger), tenant_id: ctx.tenant.id)
      assert first in ids and second in ids
      stop(pid)
    end

    test "a pause outlives a restart: the count is stored, and the next ack resolves it", ctx do
      MemorySource.push(ctx.queue, "1")
      MemorySource.push(ctx.queue, "2")

      attrs = %{
        notify_after_failures: 2,
        max_parallel: 1,
        backoff_base_ms: 100,
        backoff_max_ms: 100,
        retry_base_ms: 60_000
      }

      {trigger, pid} = start(ctx, attrs)

      for _n <- 1..2 do
        assert_receive {:run, _id, run}, 5_000
        answer(run, 500)
      end

      wait_until(fn ->
        SystemNotifications.fetch_active(reference(trigger), tenant_id: ctx.tenant.id) != nil
      end)

      # This node's counts are kept under its name while it runs it.
      here = Atom.to_string(node())
      wait_until(fn -> by_node(trigger.id)[here] == [0, 2] end)

      stop(pid)
      assert stored(trigger.id).message_failures_in_row == 2
      # A runner that stops no longer speaks for the trigger.
      assert stored(trigger.id).in_row_by_node == %{}

      # A new runner (a restart, a move to another node) counts on from it,
      # paused as the count says.
      {:ok, pid} = Runner.start_link({trigger, 1})
      assert runner_state(pid).message_failures_in_row == 2
      assert runner_state(pid).blocked_until != nil

      good = MemorySource.push(ctx.queue, "fine")
      assert_receive {:run, ^good, run}, 5_000
      answer(run, 200)
      wait_until(fn -> {good, :ack} in MemorySource.settled(ctx.queue) end)
      wait_until(fn -> stored(trigger.id).message_failures_in_row == 0 end)
      stop(pid)

      assert SystemNotifications.fetch_active(reference(trigger), tenant_id: ctx.tenant.id) ==
               nil
    end

    test "a runner that starts paused polls nothing and writes its counts under its node", ctx do
      {:ok, trigger} =
        consumer(ctx, pipeline(ctx), %{
          source_settings: %{"queue" => ctx.queue},
          record_runs: false,
          notify_after_failures: 3,
          backoff_base_ms: 60_000,
          backoff_max_ms: 60_000
        })

      Ash.Seed.seed!(TriggerState, %{
        trigger_id: trigger.id,
        tenant_id: ctx.tenant.id,
        message_failures_in_row: 4
      })

      MemorySource.push(ctx.queue, "waits")
      {:ok, pid} = Runner.start_link({trigger, 1})

      here = Atom.to_string(node())
      wait_until(fn -> by_node(trigger.id)[here] == [0, 4] end)
      refute_received {:run, _id, _run}
      assert MemorySource.pending(ctx.queue) != []

      stop(pid)
      assert by_node(trigger.id) == %{}
    end

    test "an ack lifts the pause that retried runs put on the polls", ctx do
      ids = for n <- 1..4, do: MemorySource.push(ctx.queue, "#{n}")

      {_trigger, pid} =
        start(ctx, %{
          notify_after_failures: 2,
          max_parallel: 3,
          backoff_base_ms: 60_000,
          backoff_max_ms: 60_000
        })

      assert_receive {:run, _a, run_a}, 5_000
      assert_receive {:run, _b, run_b}, 5_000
      assert_receive {:run, _c, run_c}, 5_000
      answer(run_a, 500)
      answer(run_b, 500)
      wait_until(fn -> runner_state(pid).blocked_until != nil end)

      # Without the ack the polls would wait a minute.
      answer(run_c, 200)
      assert_receive {:run, next, run}, 5_000
      assert next in ids
      answer(run, 200)
      stop(pid)
    end

    test "an ack leaves the notification that failing polls hold", ctx do
      for n <- 1..2, do: MemorySource.push(ctx.queue, "#{n}")

      {trigger, pid} =
        start(ctx, %{
          notify_after_failures: 1,
          max_parallel: 3,
          idle_delay_ms: 0,
          backoff_base_ms: 60_000,
          backoff_max_ms: 60_000
        })

      assert_receive {:run, _a, run_a}, 5_000
      assert_receive {:run, _b, run_b}, 5_000
      # The third slot's next poll fails, and the polls back off a minute.
      MemorySource.fail_next(ctx.queue, :receive, "unavailable", "the broker is away")
      wait_until(fn -> runner_state(pid).failures_in_row == 1 end)

      answer(run_a, 500)
      wait_until(fn -> runner_state(pid).message_failures_in_row == 1 end)
      answer(run_b, 200)
      wait_until(fn -> runner_state(pid).message_failures_in_row == 0 end)

      # The polls still fail: only a poll that works resolves it.
      assert SystemNotifications.fetch_active(reference(trigger), tenant_id: ctx.tenant.id)
      assert runner_state(pid).blocked_until != nil
      stop(pid)
    end

    test "retried messages that leave the queue end their run once due and polled empty", ctx do
      # The in-memory queue does not round a delay up as SQS does: no slack
      # past the retry's due time.
      previous_slack = Application.get_env(:alternera, :trigger_due_slack_ms)
      Application.put_env(:alternera, :trigger_due_slack_ms, 0)

      on_exit(fn ->
        if previous_slack,
          do: Application.put_env(:alternera, :trigger_due_slack_ms, previous_slack),
          else: Application.delete_env(:alternera, :trigger_due_slack_ms)
      end)

      id = MemorySource.push(ctx.queue, "x")

      # Due back a tenth of a second after the retry, not a second.
      {trigger, pid} =
        start(ctx, %{
          notify_after_failures: 1,
          max_parallel: 1,
          idle_delay_ms: 0,
          retry_base_ms: 100
        })

      assert_receive {:run, ^id, run}, 5_000
      answer(run, 500)

      wait_until(fn ->
        SystemNotifications.fetch_active(reference(trigger), tenant_id: ctx.tenant.id)
      end)

      # The queue's redrive moves it on: it never comes back.
      MemorySource.dead_letter(ctx.queue, id)

      wait_until(fn ->
        SystemNotifications.fetch_active(reference(trigger), tenant_id: ctx.tenant.id) == nil
      end)

      assert runner_state(pid).message_failures_in_row == 0
      stop(pid)
    end

    test "an ack that could not be settled counts as a retry, not an ack", ctx do
      id = MemorySource.push(ctx.queue, "x")

      {trigger, pid} =
        start(ctx, %{
          notify_after_failures: 1,
          max_parallel: 1,
          backoff_base_ms: 60_000,
          backoff_max_ms: 60_000
        })

      assert_receive {:run, ^id, run}, 5_000
      MemorySource.fail_next(ctx.queue, :settle, "connection", "away")
      answer(run, 200)

      wait_until(fn -> runner_state(pid).message_failures_in_row == 1 end)
      assert runner_state(pid).blocked_until != nil
      assert SystemNotifications.fetch_active(reference(trigger), tenant_id: ctx.tenant.id)
      stop(pid)
    end

    test "a poll timer's message that comes after it was replaced starts no poll", ctx do
      {_trigger, pid} = start(ctx, %{idle_delay_ms: 60_000, max_parallel: 1})
      wait_until(fn -> match?({_timer, _token, :idle}, runner_state(pid).poll_timer) end)
      timer = runner_state(pid).poll_timer

      send(pid, {:poll, make_ref()})
      assert runner_state(pid).poll_timer == timer
      assert runner_state(pid).poll == nil
      stop(pid)
    end

    test "a poll that works ends the failures in a row, retried messages or not", ctx do
      id = MemorySource.push(ctx.queue, "x")
      {trigger, pid} = start(ctx, %{notify_after_failures: 3, max_parallel: 1})

      assert_receive {:run, ^id, run}, 5_000
      MemorySource.fail_next(ctx.queue, :receive, "unavailable", "the broker is away")
      answer(run, 500)

      wait_until(fn -> runner_state(pid).failures_in_row == 1 end)
      assert runner_state(pid).message_failures_in_row == 1
      polls = all_polls(trigger, pid)
      wait_until(fn -> all_polls(trigger, pid) > polls end)
      assert runner_state(pid).failures_in_row == 0

      MemorySource.advance(ctx.queue, 1_000)
      assert_receive {:run, ^id, run}, 5_000
      answer(run, 200)
      stop(pid)
    end

    test "a failed poll leaves the source open until the runs settling through it end", ctx do
      id = MemorySource.push(ctx.queue, "x")
      {_trigger, pid} = start(ctx, %{idle_delay_ms: 0, max_parallel: 2})

      assert_receive {:run, ^id, run}, 5_000
      MemorySource.fail_next(ctx.queue, :receive, "unavailable", "the broker is away")
      wait_until(fn -> runner_state(pid).reopen? end)

      # Kept for the run in flight, and no poll starts before it ends.
      state = runner_state(pid)
      assert state.source != nil
      assert state.poll == nil

      answer(run, 200)
      wait_until(fn -> MemorySource.settled(ctx.queue) == [{id, :ack}] end)
      wait_until(fn -> not runner_state(pid).reopen? end)
      stop(pid)
    end

    test "a stop releases what a poll in flight brings, lets a run settle, and ends", ctx do
      id = MemorySource.push(ctx.queue, "first")
      {trigger, pid} = start(ctx, %{source_settings: @long_poll})
      assert_receive {:run, ^id, run}, 5_000
      # The second slot's poll is waiting on the empty queue.
      wait_until(fn -> runner_state(pid).poll != nil end)

      ref = Process.monitor(pid)
      Runner.stop(pid)
      late = MemorySource.push(ctx.queue, "late")
      wait_until(fn -> {late, {:retry, 0}} in MemorySource.settled(ctx.queue) end)
      # Given back, not started: the first message's run is the only one.
      assert [%{id: ^id}] = Map.values(runner_state(pid).messages)
      refute_received {:run, ^late, _pid}

      answer(run, 200)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 10_000
      assert {id, :ack} in MemorySource.settled(ctx.queue)
      assert MemorySource.pending(ctx.queue) == [late]

      # What it gave back counts as retried, so what was received adds up.
      state = stored(trigger.id)
      assert {state.received, state.acked, state.retried} == {2, 1, 1}
    end

    test "an answer too large to read halves what the polls ask for, until polls work", ctx do
      for n <- 1..8, do: MemorySource.push(ctx.queue, "#{n}")
      MemorySource.fail_next(ctx.queue, :receive, "response_too_large", "larger than 1 bytes")
      {trigger, pid} = start(ctx, %{max_parallel: 1, batch_size: 10})

      # The second poll asks for half: one runs, four wait on this node.
      assert_receive {:run, _first, run}, 5_000
      wait_until(fn -> :queue.len(runner_state(pid).queued) == 4 end)
      assert runner_state(pid).poll_limit == 5

      # Ten polls that work raise the limit by one; at the source's batch
      # it is lifted.
      :sys.replace_state(pid, &%{&1 | poll_limit: 9, polls_at_limit: 9})
      answer(run, 200)

      for _n <- 1..4 do
        assert_receive {:run, _id, run}, 5_000
        answer(run, 200)
      end

      # The next poll brings the last three and lifts the limit.
      assert_receive {:run, _id, run}, 5_000
      assert runner_state(pid).poll_limit == nil
      answer(run, 200)

      for _n <- 1..2 do
        assert_receive {:run, _id, run}, 5_000
        answer(run, 200)
      end

      wait_until(fn -> length(MemorySource.settled(ctx.queue)) == 8 end)
      stop(pid)

      state = stored(trigger.id)
      assert state.last_consumer_error =~ "could not receive: response_too_large"
      assert {state.received, state.acked} == {8, 8}
    end

    test "empty polls leave a lowered limit; a poll that brings messages counts", ctx do
      {trigger, pid} = start(ctx, %{max_parallel: 1, batch_size: 10})
      :sys.replace_state(pid, &%{&1 | poll_limit: 3, polls_at_limit: 9})

      # Three empty polls after the limit was lowered (and the one that may
      # have been in flight then).
      polls = all_polls(trigger, pid)
      wait_until(fn -> all_polls(trigger, pid) >= polls + 4 end)
      assert %{poll_limit: 3, polls_at_limit: 9} = runner_state(pid)

      MemorySource.push(ctx.queue, "1")
      assert_receive {:run, _id, run}, 5_000
      assert %{poll_limit: 4, polls_at_limit: 0} = runner_state(pid)
      answer(run, 200)
      wait_until(fn -> length(MemorySource.settled(ctx.queue)) == 1 end)
      stop(pid)
    end

    test "an answer too large at one message a poll keeps asking for one", ctx do
      MemorySource.push(ctx.queue, "1")
      MemorySource.fail_next(ctx.queue, :receive, "response_too_large", "larger than 1 bytes")
      {_trigger, pid} = start(ctx, %{max_parallel: 1})

      assert_receive {:run, _id, run}, 5_000
      assert runner_state(pid).poll_limit == nil
      answer(run, 200)
      wait_until(fn -> length(MemorySource.settled(ctx.queue)) == 1 end)
      stop(pid)
    end

    test "a batch of 10 at one at a time runs them one after another from one poll", ctx do
      ids = for n <- 1..3, do: MemorySource.push(ctx.queue, "#{n}")
      # A long idle delay: after the batch, one empty poll and no more.
      {trigger, pid} = start(ctx, %{max_parallel: 1, batch_size: 10, idle_delay_ms: 60_000})

      assert_receive {:run, first, run_a}, 5_000
      # One poll brought all three; two wait on this node, held by the queue.
      wait_until(fn -> :queue.len(runner_state(pid).queued) == 2 end)
      assert MemorySource.pending(ctx.queue) |> length() == 3
      only_running(pid, 1, 2)

      answer(run_a, 200)
      assert_receive {:run, second, run_b}, 5_000
      only_running(pid, 1, 1)
      answer(run_b, 200)
      assert_receive {:run, third, run_c}, 5_000
      answer(run_c, 200)

      # Run in the order received.
      assert [first, second, third] == ids
      wait_until(fn -> length(MemorySource.settled(ctx.queue)) == 3 end)
      # The poll after the batch: it comes back empty, then the idle delay.
      wait_until(fn -> runner_state(pid).poll_timer != nil end)
      stop(pid)

      # One poll brought all three; the second was the empty one.
      state = stored(trigger.id)
      assert {state.received, state.acked, state.polls} == {3, 3, 2}
    end

    test "an update with fewer slots gives the queued messages back at once", ctx do
      ids = for n <- 1..3, do: MemorySource.push(ctx.queue, "#{n}")
      {trigger, pid} = start(ctx, %{max_parallel: 2, batch_size: 6}, 2)
      [first, second, third] = ids

      assert_receive {:run, ^first, run_a}, 5_000
      assert_receive {:run, ^second, run_b}, 5_000
      wait_until(fn -> :queue.len(runner_state(pid).queued) == 1 end)

      # A smaller share: the third was held for two slots, not one.
      Runner.update(pid, trigger, 1)
      wait_until(fn -> {third, {:retry, 0}} in MemorySource.settled(ctx.queue) end)
      assert :queue.is_empty(runner_state(pid).queued)

      answer(run_a, 200)
      answer(run_b, 200)
      # Back on the queue, it is polled again and runs.
      assert_receive {:run, ^third, run_c}, 5_000
      answer(run_c, 200)
      wait_until(fn -> {third, :ack} in MemorySource.settled(ctx.queue) end)
      stop(pid)
    end

    test "a queued message whose settle fails is due back from its receipt", ctx do
      first = MemorySource.push(ctx.queue, "1")
      second = MemorySource.push(ctx.queue, "2")
      {trigger, pid} = start(ctx, %{max_parallel: 1, batch_size: 2, idle_delay_ms: 60_000})

      assert_receive {:run, ^first, run_a}, 5_000
      Process.sleep(100)
      answer(run_a, 200)
      assert_receive {:run, ^second, run_b}, 5_000

      MemorySource.fail_next(ctx.queue, :settle, "connection", "away")
      answer(run_b, 200)
      wait_until(fn -> runner_state(pid).message_failures_in_row == 1 end)

      # It waited at least 100 ms in the queue: due back that much before a
      # whole hold from now (counted from its settle, it would be due a few
      # ms before).
      due = runner_state(pid).retries_due_at
      whole = System.monotonic_time(:millisecond) + Consumer.hold_ms(trigger)
      assert due <= whole - 100
      stop(pid)
    end

    test "an update that only adds slots keeps the queue", ctx do
      for n <- 1..3, do: MemorySource.push(ctx.queue, "#{n}")
      {trigger, pid} = start(ctx, %{max_parallel: 1, batch_size: 3})

      assert_receive {:run, _first, run_a}, 5_000
      wait_until(fn -> :queue.len(runner_state(pid).queued) == 2 end)

      Runner.update(pid, %{trigger | max_parallel: 3}, 3)
      assert_receive {:run, _second, run_b}, 5_000
      assert_receive {:run, _third, run_c}, 5_000
      refute Enum.any?(MemorySource.settled(ctx.queue), &match?({_id, {:retry, 0}}, &1))

      for run <- [run_a, run_b, run_c], do: answer(run, 200)
      wait_until(fn -> length(MemorySource.settled(ctx.queue)) == 3 end)
      stop(pid)
    end

    test "a batch of 1 at four at a time runs four at once and queues nothing", ctx do
      ids = for n <- 1..5, do: MemorySource.push(ctx.queue, "#{n}")
      {_trigger, pid} = start(ctx, %{max_parallel: 4, batch_size: 1})

      runs =
        for _n <- 1..4 do
          assert_receive {:run, id, run}, 5_000
          {id, run}
        end

      only_running(pid, 4)
      # The fifth is still in the source, not held here.
      assert ids -- Enum.map(runs, &elem(&1, 0)) == [List.last(ids)]

      for {_id, run} <- runs, do: answer(run, 200)
      assert_receive {:run, fifth, run_e}, 5_000
      assert fifth == List.last(ids)
      answer(run_e, 200)
      wait_until(fn -> length(MemorySource.settled(ctx.queue)) == 5 end)
      stop(pid)
    end

    test "a queued message's retry delay counts its wait on this node", ctx do
      first = MemorySource.push(ctx.queue, "1")
      second = MemorySource.push(ctx.queue, "2")

      {_trigger, pid} =
        start(ctx, %{
          max_parallel: 1,
          batch_size: 2,
          timeout_ms: 1_000,
          retry_base_ms: 40_000,
          retry_max_ms: 40_000,
          source_settings: %{"queue" => ctx.queue, "max_hold_ms" => 40_000}
        })

      assert_receive {:run, ^first, run_a}, 5_000
      Process.sleep(100)
      answer(run_a, 200)
      assert_receive {:run, ^second, run_b}, 5_000
      answer(run_b, 503)

      # What is left of the 40 000 ms hold after a wait of at least 100 ms
      # in the local queue and the 5 000 ms slack: never more than 34 900 ms
      # (35 000 ms less the run's few ms, had the wait not counted).
      wait_until(fn -> length(MemorySource.settled(ctx.queue)) == 2 end)
      assert [{^first, :ack}, {^second, {:retry, delay}}] = MemorySource.settled(ctx.queue)
      assert delay <= 34_900
      stop(pid)
    end

    test "a stop releases the queued messages at once and ends when the run does", ctx do
      ids = for n <- 1..3, do: MemorySource.push(ctx.queue, "#{n}")
      {trigger, pid} = start(ctx, %{max_parallel: 1, batch_size: 3})
      [first, second, third] = ids

      assert_receive {:run, ^first, run}, 5_000
      wait_until(fn -> :queue.len(runner_state(pid).queued) == 2 end)

      ref = Process.monitor(pid)
      Runner.stop(pid)

      # Given back while the run is still in flight, not after it.
      wait_until(fn ->
        {second, {:retry, 0}} in MemorySource.settled(ctx.queue) and
          {third, {:retry, 0}} in MemorySource.settled(ctx.queue)
      end)

      only_running(pid, 1)

      answer(run, 200)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 10_000
      assert {first, :ack} in MemorySource.settled(ctx.queue)
      assert Enum.sort(MemorySource.pending(ctx.queue)) == Enum.sort([second, third])

      state = stored(trigger.id)
      assert {state.received, state.acked, state.retried} == {3, 1, 2}
    end

    test "a release at the stop that fails counts its messages not settled", ctx do
      id = MemorySource.push(ctx.queue, "first")
      {trigger, pid} = start(ctx, %{source_settings: @long_poll})
      assert_receive {:run, ^id, run}, 5_000
      wait_until(fn -> runner_state(pid).poll != nil end)
      # Only what a crashed run needs is held, never the body.
      assert [%{id: ^id, receive_count: 1} = entry] = Map.values(runner_state(pid).messages)
      refute Map.has_key?(entry, :message)

      ref = Process.monitor(pid)
      Runner.stop(pid)
      MemorySource.fail_next(ctx.queue, :settle, "connection", "away")
      _late = MemorySource.push(ctx.queue, "late")
      wait_until(fn -> runner_state(pid).releasing == %{} and runner_state(pid).poll == nil end)

      answer(run, 200)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 10_000

      state = stored(trigger.id)
      assert {state.received, state.acked, state.retried, state.settle_failed} == {2, 1, 0, 1}
      assert state.last_consumer_error =~ "could not release 1 of 1"
    end

    test "an update while the first poll opens the source opens it anew", ctx do
      other = "q#{System.unique_integer([:positive])}"
      {:ok, _agent} = MemorySource.start_queue(other)

      {trigger, pid} =
        start(ctx, %{idle_delay_ms: 0, max_parallel: 1, source_settings: @long_poll})

      # The first poll is opening and waiting on the empty queue.
      wait_until(fn -> runner_state(pid).poll != nil and runner_state(pid).source == nil end)
      Runner.update(pid, %{trigger | source_settings: Map.put(@short_poll, "queue", other)}, 1)
      assert runner_state(pid).reopen?

      id = MemorySource.push(other, "x")
      assert_receive {:run, ^id, run}, 5_000
      answer(run, 200)
      wait_until(fn -> MemorySource.settled(other) == [{id, :ack}] end)
      stop(pid)
    end

    test "a message the input cannot hold is rejected and does not pause the consumer", ctx do
      # Its body is the run's request body, whatever its size: only the rest
      # of the message is an input, and attributes that are not text are no
      # JSON.
      unfit = for _n <- 1..2, do: MemorySource.push(ctx.queue, "x", %{"k" => <<0xFF, 0xFE>>})
      {trigger, pid} = start(ctx, %{notify_after_failures: 1, max_parallel: 1})

      wait_until(fn -> length(MemorySource.settled(ctx.queue)) == 2 end)
      good = MemorySource.push(ctx.queue, "fine")
      assert_receive {:run, ^good, run}, 5_000
      answer(run, 200)
      wait_until(fn -> {good, :ack} in MemorySource.settled(ctx.queue) end)
      stop(pid)

      assert Enum.all?(unfit, fn id ->
               {id, {:retry, 1_000}} in MemorySource.settled(ctx.queue)
             end)

      assert SystemNotifications.fetch_active(reference(trigger), tenant_id: ctx.tenant.id) ==
               nil

      assert stored(trigger.id).rejected == 2
    end

    test "a settle that fails is counted and the consumer goes on", ctx do
      first = MemorySource.push(ctx.queue, "1")
      {trigger, pid} = start(ctx, %{max_parallel: 1})

      assert_receive {:run, ^first, run}, 5_000
      MemorySource.fail_next(ctx.queue, :settle, "connection", "away")
      answer(run, 200)

      second = MemorySource.push(ctx.queue, "2")
      assert_receive {:run, ^second, run}, 5_000
      answer(run, 200)
      wait_until(fn -> {second, :ack} in MemorySource.settled(ctx.queue) end)
      stop(pid)

      state = stored(trigger.id)
      assert {state.settle_failed, state.acked} == {1, 1}
      assert state.last_consumer_error =~ "could not settle: connection: away"
      assert Enum.any?(state.last_runs, &(&1["verdict"] == "unsettled"))
    end

    test "settles the messages whose runs end together in one call", ctx do
      # The production gathering, which this test is about.
      Application.delete_env(:alternera, :trigger_settle_gather_ms)
      ids = for n <- 1..4, do: MemorySource.push(ctx.queue, "#{n}")
      {_trigger, pid} = start(ctx, %{max_parallel: 4})

      runs =
        for _id <- ids do
          assert_receive {:run, _id, run}, 5_000
          run
        end

      Enum.each(runs, &answer(&1, 200))

      wait_until(fn -> length(MemorySource.settled(ctx.queue)) == 4 end)
      stop(pid)

      settles = for {:settle, n} <- MemorySource.calls(ctx.queue), do: n
      assert Enum.sum(settles) == 4
      assert Enum.max(settles) > 1
    end

    test "a source that extends holds is received short and kept alive while the run lasts",
         ctx do
      id = MemorySource.push(ctx.queue, "1")

      {trigger, pid} =
        start(ctx, %{
          max_parallel: 1,
          timeout_ms: 60_000,
          source_settings: %{"queue" => ctx.queue, "extend_hold" => true}
        })

      assert Consumer.hold_ms(trigger) > Settler.short_hold_ms()
      assert_receive {:run, ^id, run}, 5_000

      # Received for the short hold, not the trigger's whole hold.
      first = MemorySource.visible_at(ctx.queue, id) - System.monotonic_time(:millisecond)
      assert first <= Settler.short_hold_ms()
      assert first > Settler.short_hold_ms() - 5_000

      # A beat later the hold runs a short hold from then.
      MemorySource.advance(ctx.queue, 30_000)
      send(runner_state(pid).settler, :beat)
      wait_until(fn -> {:extend, 1} in MemorySource.calls(ctx.queue) end)

      now = System.monotonic_time(:millisecond) + 30_000
      assert MemorySource.visible_at(ctx.queue, id) > now + Settler.short_hold_ms() - 5_000

      # Once settled it is extended no more.
      answer(run, 200)
      wait_until(fn -> {id, :ack} in MemorySource.settled(ctx.queue) end)
      settler = runner_state(pid).settler
      send(settler, :beat)
      # The beat is handled, holds nothing and starts no extend.
      assert %{holds: holds, extending: extending} = :sys.get_state(settler)
      assert holds == %{} and extending == %{}
      stop(pid)

      assert Enum.count(MemorySource.calls(ctx.queue), &match?({:extend, _n}, &1)) == 1
    end

    test "a source that extends holds is held the whole way when that is short", ctx do
      id = MemorySource.push(ctx.queue, "1")

      {trigger, pid} =
        start(ctx, %{
          max_parallel: 1,
          timeout_ms: 10_000,
          source_settings: %{"queue" => ctx.queue, "extend_hold" => true}
        })

      assert_receive {:run, ^id, run}, 5_000
      left = MemorySource.visible_at(ctx.queue, id) - System.monotonic_time(:millisecond)
      assert left > Consumer.hold_ms(trigger) - 5_000
      assert map_size(:sys.get_state(runner_state(pid).settler).holds) == 0

      answer(run, 200)
      wait_until(fn -> {id, :ack} in MemorySource.settled(ctx.queue) end)
      stop(pid)
    end

    test "an extend that fails is a consumer error and the hold is tried again", ctx do
      id = MemorySource.push(ctx.queue, "1")

      {trigger, pid} =
        start(ctx, %{
          max_parallel: 1,
          timeout_ms: 60_000,
          source_settings: %{"queue" => ctx.queue, "extend_hold" => true}
        })

      assert_receive {:run, ^id, run}, 5_000
      MemorySource.fail_next(ctx.queue, :extend, "connection", "away")
      settler = runner_state(pid).settler
      send(settler, :beat)

      # Told to the runner, written at its next flush.
      wait_until(fn ->
        text =
          case runner_state(pid).pending.consumer_error do
            {text, _at} -> text
            nil -> by_error(trigger.id)
          end

        text =~ "could not keep the hold of 1 message"
      end)

      # Still held, so the next beat extends it.
      assert Map.has_key?(:sys.get_state(settler).holds, "#{id}/1")
      send(settler, :beat)
      wait_until(fn -> {:extend, 1} in MemorySource.calls(ctx.queue) end)

      answer(run, 200)
      wait_until(fn -> {id, :ack} in MemorySource.settled(ctx.queue) end)
      stop(pid)

      assert stored(trigger.id).last_consumer_error =~ "connection: away"
    end

    test "a message run that crashes leaves its hold to lapse", ctx do
      id = MemorySource.push(ctx.queue, "1")

      {_trigger, pid} =
        start(ctx, %{
          max_parallel: 1,
          timeout_ms: 60_000,
          source_settings: %{"queue" => ctx.queue, "extend_hold" => true}
        })

      assert_receive {:run, ^id, run}, 5_000
      settler = runner_state(pid).settler
      assert Map.has_key?(:sys.get_state(settler).holds, "#{id}/1")

      # The forward call runs in the message's task.
      Process.exit(run, :kill)

      wait_until(fn -> map_size(:sys.get_state(settler).holds) == 0 end)
      stop(pid)
    end

    test "a stopped runner's settler ends with it", ctx do
      id = MemorySource.push(ctx.queue, "1")
      {_trigger, pid} = start(ctx, %{max_parallel: 1})

      assert_receive {:run, ^id, run}, 5_000
      settler = runner_state(pid).settler
      ref = Process.monitor(settler)
      answer(run, 200)
      stop(pid)

      assert_receive {:DOWN, ^ref, :process, ^settler, _reason}, 1_000
    end

    test "a settler that crashes is replaced at once and keeps the messages' holds", ctx do
      id = MemorySource.push(ctx.queue, "1")

      {_trigger, pid} =
        start(ctx, %{
          max_parallel: 1,
          timeout_ms: 60_000,
          source_settings: %{"queue" => ctx.queue, "extend_hold" => true}
        })

      assert_receive {:run, ^id, run}, 5_000
      old = runner_state(pid).settler
      killed_at = System.monotonic_time(:millisecond)
      Process.exit(old, :kill)

      wait_until(fn ->
        settler = runner_state(pid).settler

        is_pid(settler) and settler != old and Process.alive?(settler) and
          Map.has_key?(:sys.get_state(settler).holds, "#{id}/1")
      end)

      # Held a short hold from the takeover, not from the receipt, so a
      # message received more than a short hold ago is extended, not dropped.
      %{held_to: held_to} = :sys.get_state(runner_state(pid).settler).holds["#{id}/1"]
      assert held_to >= killed_at + Settler.short_hold_ms()

      # The run settles through the new one.
      answer(run, 200)
      wait_until(fn -> {id, :ack} in MemorySource.settled(ctx.queue) end)
      stop(pid)
    end

    test "polls for no more than its share", ctx do
      for n <- 1..5, do: MemorySource.push(ctx.queue, "#{n}")
      {_trigger, pid} = start(ctx, %{max_parallel: 4}, 2)

      assert_receive {:run, _id, run_a}, 5_000
      assert_receive {:run, _id, run_b}, 5_000
      # Two loops: no poll for a third while both run.
      only_running(pid, 2)
      answer(run_a, 200)
      answer(run_b, 200)
      assert_receive {:run, _id, run}, 5_000
      answer(run, 200)
      assert_receive {:run, _id, run}, 5_000
      answer(run, 200)
      assert_receive {:run, _id, run}, 5_000
      answer(run, 200)
      wait_until(fn -> length(MemorySource.settled(ctx.queue)) == 5 end)
      stop(pid)
    end

    test "takes an expired lease without waiting out timeout_ms", ctx do
      id = MemorySource.push(ctx.queue, "x")

      {:ok, trigger} =
        consumer(ctx, pipeline(ctx), %{
          source_settings: %{"queue" => ctx.queue},
          record_runs: false,
          timeout_ms: 600_000
        })

      assert {:ok, :free} = Lease.acquire({trigger.id, nil}, ctx.tenant.id, :gone@host)

      Repo.query!(
        "UPDATE pipeline_trigger_states SET lease_expires_at = now() - interval '1 second' " <>
          "WHERE trigger_id = $1",
        [Ecto.UUID.dump!(trigger.id)]
      )

      {:ok, pid} = Runner.start_link({trigger, 1})
      assert_receive {:run, ^id, run}, 5_000
      answer(run, 200)
      stop(pid)
    end

    test "has no Run now", ctx do
      {:ok, trigger} = consumer(ctx, pipeline(ctx), %{source_settings: %{"queue" => ctx.queue}})
      assert {:error, message} = Triggers.run_now(trigger)
      assert message =~ "runs when a message arrives"
    end
  end

  defp stored_polls(trigger_id) do
    case Ash.get(
           TriggerState,
           %{
             trigger_id: trigger_id,
             environment_id: Unit.live_uuid()
           },
           authorize?: false
         ) do
      {:ok, state} -> state.polls
      _none -> 0
    end
  end

  # The polls written and those the runner holds for its next write. The
  # written ones are read first: a write between the two reads then
  # undercounts, never counts a poll twice.
  defp all_polls(trigger, pid) do
    written = stored_polls(trigger.id)
    written + :sys.get_state(pid).pending.polls
  end

  defp reference(trigger), do: "pipeline_trigger_failing:" <> trigger.id

  defp wait_until(check, attempts \\ 1_000) do
    cond do
      check.() -> :ok
      attempts == 0 -> flunk("the consumer never got there")
      true -> Process.sleep(5) && wait_until(check, attempts - 1)
    end
  end

  describe "an export and import" do
    test "keeps the source, its settings, the retry times and the batch", ctx do
      runner =
        create_proxy_user(ctx.tenant, %{display_name: "queue-runner", pipelines_may_act_as: true})

      {:ok, trigger} =
        consumer(ctx, pipeline(ctx), %{
          proxy_user_id: runner.id,
          source_settings: %{"queue" => "{{QUEUE_NAME}}", "max_hold_ms" => 600_000},
          retry_base_ms: 1_000,
          retry_max_ms: 60_000,
          batch_size: 5
        })

      doc = Transfer.document(trigger, %{to_string(runner.id) => "queue-runner"})

      assert %{
               "mode" => "source",
               "source" => "memory_queue",
               "source_settings" => %{"queue" => "{{QUEUE_NAME}}", "max_hold_ms" => 600_000},
               "retry_base_ms" => 1_000,
               "retry_max_ms" => 60_000,
               "batch_size" => 5
             } = doc

      other = create_tenant()
      create_proxy_user(other, %{display_name: "queue-runner", pipelines_may_act_as: true})
      admin = create_user(%{current_tenant_id: other.id})
      target = pipeline(%{tenant: other})

      assert [{:created, _name}] =
               Transfer.write(target.id, [Map.delete(doc, "proxy_user_id")], other.id, admin)

      [copy] = Trigger.list_for_tenant!(other.id, authorize?: false, tenant: other.id)
      assert copy.mode == :source
      assert copy.source == "memory_queue"
      assert copy.source_settings == doc["source_settings"]
      assert {copy.retry_base_ms, copy.retry_max_ms, copy.enabled} == {1_000, 60_000, false}
      assert copy.batch_size == 5
    end

    test "names the variables of the source's settings in the file's requires", ctx do
      work = pipeline(ctx)
      {:ok, _trigger} = consumer(ctx, work, %{source_settings: %{"queue" => "{{QUEUE_NAME}}"}})

      exported = Exporter.export_pipeline(work, nil, nil, triggers: :read)

      assert %{"requires" => %{"variables" => [variable]}} =
               Exporter.with_requires(
                 exported,
                 Exporter.with_triggers([work], [exported]),
                 ctx.tenant.id
               )

      assert %{"name" => "QUEUE_NAME", "kind" => "plain", "used_in" => [%{"trigger" => _}]} =
               variable
    end
  end

  describe "a spread consumer" do
    test "shares its runs over the nodes, as a continuous trigger does", ctx do
      {:ok, trigger} = consumer(ctx, pipeline(ctx), %{placement: :spread, max_parallel: 5})
      members = [:a@host, :b@host]

      assert Enum.sum(Enum.map(members, &Coordinator.share(trigger, members, &1))) == 5
      assert Enum.all?(members, &(Coordinator.share(trigger, members, &1) > 0))
    end
  end

  describe "the state" do
    setup ctx do
      {:ok, trigger} = consumer(ctx, pipeline(ctx))
      %{trigger: trigger}
    end

    defp state(trigger_id) do
      TriggerState
      |> Ash.get!(
        %{
          trigger_id: trigger_id,
          environment_id: Unit.live_uuid()
        },
        authorize?: false
      )
    end

    test "a consumer's counters add over flushes, as two nodes would write them", ctx do
      first = ~U[2026-11-14 10:00:00.000000Z]
      later = ~U[2026-11-14 10:05:00.000000Z]

      node_a =
        State.empty()
        |> State.add_poll(3, later)
        |> State.add_poll(0, later)
        |> State.add_settled(:acked, 2)
        |> State.add_settled(:retried, 1)
        |> State.add_consumer_error("the broker is away", later)

      node_b =
        State.empty()
        |> State.add_poll(2, first)
        |> State.add_settled(:rejected, 1)
        |> State.add_settled(:settle_failed, 1)
        |> State.add_consumer_error("an older error", first)

      refute State.empty?(node_a)
      assert State.flush({ctx.trigger.id, nil}, ctx.tenant.id, node_a, 0, 0) == :ok
      # The slower node writes after: the counts add, the newer times win.
      assert State.flush({ctx.trigger.id, nil}, ctx.tenant.id, node_b, 0, 0) == :ok

      state = state(ctx.trigger.id)
      assert state.received == 5
      assert state.polls == 3
      assert state.empty_polls == 1
      assert {state.acked, state.retried, state.rejected, state.settle_failed} == {2, 1, 1, 1}
      assert state.last_received_at == later
      assert state.last_polled_at == later
      assert state.last_consumer_error == "the broker is away"
      assert state.last_consumer_error_at == later
    end

    test "an empty poll moves the last poll, not the last receive", ctx do
      first = ~U[2026-11-14 10:00:00.000000Z]
      later = ~U[2026-11-14 10:05:00.000000Z]

      pending = State.empty() |> State.add_poll(1, first) |> State.add_poll(0, later)
      assert State.flush({ctx.trigger.id, nil}, ctx.tenant.id, pending, 0, 0) == :ok

      state = state(ctx.trigger.id)
      assert state.last_received_at == first
      assert state.last_polled_at == later
    end

    test "a trigger keeps its kind, so a schedule's runs and a source's messages never share counts",
         ctx do
      assert {:error, error} =
               ctx.trigger
               |> Ash.Changeset.for_update(
                 :update,
                 %{mode: :continuous, source: nil, source_settings: %{}},
                 authorize?: false
               )
               |> Ash.update(authorize?: false)

      assert Exception.message(error) =~
               "a source trigger stays one: create a schedule trigger instead"

      {:ok, continuous} =
        consumer(ctx, pipeline(ctx), %{mode: :continuous, source: nil, source_settings: %{}})

      assert {:error, error} =
               continuous
               |> Ash.Changeset.for_update(
                 :update,
                 %{mode: :source, source: "memory_queue", source_settings: %{"queue" => "q"}},
                 authorize?: false
               )
               |> Ash.update(authorize?: false)

      assert Exception.message(error) =~ "a schedule trigger stays one"

      # Between the schedule modes the counts stay.
      assert State.flush(
               {continuous.id, nil},
               ctx.tenant.id,
               State.add_skipped(State.empty()),
               0,
               0
             ) ==
               :ok

      continuous
      |> Ash.Changeset.for_update(:update, %{mode: :interval, interval_ms: 60_000},
        authorize?: false
      )
      |> Ash.update!(authorize?: false)

      assert state(continuous.id).skipped == 1
    end

    test "only a source trigger records its source's calls", ctx do
      assert {:error, error} =
               consumer(ctx, pipeline(ctx), %{
                 mode: :continuous,
                 source: nil,
                 source_settings: %{},
                 record_source_calls: :all
               })

      assert Exception.message(error) =~ "only a source trigger has a source"

      assert {:ok, updated} =
               ctx.trigger
               |> Ash.Changeset.for_update(:update, %{record_source_calls: :messages},
                 authorize?: false
               )
               |> Ash.update(authorize?: false)

      assert updated.record_source_calls == :messages
    end

    test "a run's entry says which message it ran and what became of it", ctx do
      pending =
        State.empty()
        |> State.add_run(%{
          outcome: :done,
          at: DateTime.utc_now(),
          duration_ms: 12,
          error: nil,
          exchange_id: nil,
          message_id: "m-1",
          receive_count: 2,
          verdict: :ack
        })

      assert State.flush({ctx.trigger.id, nil}, ctx.tenant.id, pending, 0, 0) == :ok

      assert [%{"message_id" => "m-1", "receive_count" => 2, "verdict" => "ack"}] =
               state(ctx.trigger.id).last_runs
    end

    test "a long consumer error is cut at 500 bytes, never inside a character" do
      text = String.duplicate("å", 400)

      {cut, _at} =
        State.add_consumer_error(State.empty(), text, DateTime.utc_now()).consumer_error

      assert byte_size(cut) == 500
      assert String.valid?(cut)

      {cut, _at} =
        State.add_consumer_error(State.empty(), "a" <> text, DateTime.utc_now()).consumer_error

      assert byte_size(cut) == 499
      assert String.valid?(cut)
    end
  end
end
