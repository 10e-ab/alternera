defmodule Alternera.Pipelines.TriggersTest do
  @moduledoc """
  Pipeline triggers (`Pipelines.Trigger`, `Pipelines.Triggers`): a run as
  a call through the forward side and its recording, the state of a trigger
  deleted under its runner, and Run now. The rest is `TriggersRunnerTest`'s,
  which runs async.

  async: false — runs go through `Proxy.ForwardCall`, whose handler and the
  application's recorder write in shared sandbox mode; the deleted
  trigger's test refutes any error in a log captured from every process;
  Run now sets the VM-wide `:pipeline_triggers_enabled`.
  """
  use ExUnit.Case, async: false

  import Alternera.PipelineFactory, only: [insert_pipeline: 1]
  import Alternera.TenantVarFixtures, only: [create_variable: 3, create_variable: 4]
  import Alternera.TestHelpers
  import ExUnit.CaptureLog

  require Ash.Query

  alias Alternera.Pipelines.PipelineExecution
  alias Alternera.Pipelines.Trigger
  alias Alternera.Pipelines.Triggers
  alias Alternera.Pipelines.Triggers.Run
  alias Alternera.Pipelines.Triggers.Runner
  alias Alternera.Pipelines.Triggers.State
  alias Alternera.Pipelines.Triggers.Unit
  alias Alternera.Pipelines.TriggerState
  alias Alternera.Repo
  alias Alternera.TrafficRepo

  @moduletag timeout: 60_000

  setup do
    checkout_proxy_repos!()
    tenant = create_tenant()
    user = create_client(tenant, %{pipelines_may_act_as: true})
    %{tenant: tenant, user: user}
  end

  defp return_step(template),
    do: %{"id" => "return", "plugin" => "return", "settings" => %{"value" => template}}

  defp callee(ctx, implementation, attrs \\ %{}) do
    insert_pipeline(
      Map.merge(
        %{
          tenant_id: ctx.tenant.id,
          name: "consumer #{System.unique_integer([:positive])}",
          host_pattern: "queue.invalid",
          enabled: true,
          private: true,
          before: [],
          implementation: implementation,
          after: []
        },
        attrs
      )
    )
  end

  defp trigger(ctx, pipeline, attrs) do
    Trigger
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: ctx.tenant.id,
          name: "s#{System.unique_integer([:positive])}",
          pipeline_id: pipeline.id,
          as_client_id: ctx.user.id,
          mode: :interval,
          interval_ms: 60_000
        },
        attrs
      ),
      authorize?: false
    )
    |> Ash.create(authorize?: false)
  end

  defp trigger!(ctx, pipeline, attrs \\ %{}) do
    {:ok, trigger} = trigger(ctx, pipeline, attrs)
    trigger
  end

  # A run is recorded under the reserved name, its default port written out.
  defp rows(tenant_id, name, attempts \\ 100) do
    {:ok, %{rows: rows}} =
      TrafficRepo.query(
        "SELECT id, status_code FROM http_exchanges WHERE tenant_id = $1 AND url LIKE $2",
        [Ecto.UUID.dump!(tenant_id), "http://#{Run.host()}%/" <> name]
      )

    if rows == [] and attempts > 0 do
      Process.sleep(20)
      rows(tenant_id, name, attempts - 1)
    else
      rows
    end
  end

  defp executions(tenant_id, exchange_id, attempts \\ 100) do
    found =
      PipelineExecution
      |> Ash.Query.filter(exchange_id == ^exchange_id)
      |> Ash.Query.put_context(:unbounded_traffic_scan, "a test's own tenant")
      |> Ash.read!(tenant: tenant_id, authorize?: false)

    if found == [] and attempts > 0 do
      Process.sleep(20)
      executions(tenant_id, exchange_id, attempts - 1)
    else
      found
    end
  end

  # An origin that sends each request's head to the test and answers 200.
  defp start_origin do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    parent = self()

    pid =
      spawn_link(fn ->
        {:ok, sock} = :gen_tcp.accept(listener, 30_000)
        {:ok, head} = :gen_tcp.recv(sock, 0, 5_000)
        send(parent, {:origin_request, head})
        :gen_tcp.send(sock, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
        Process.sleep(1_000)
      end)

    on_exit(fn -> Process.exit(pid, :kill) end)
    port
  end

  describe "a run" do
    test "calls the pipeline with the trigger's inputs and records the exchange", ctx do
      pipeline =
        callee(ctx, [return_step("hello ${input.who}")], %{
          parameters: [%{"name" => "who", "required" => true}]
        })

      trigger = trigger!(ctx, pipeline, %{inputs: %{"who" => "world"}})

      assert %{outcome: :done, error: nil, exchange_id: id} = Run.run(trigger)
      assert is_binary(id)

      assert [[_id, 200]] = rows(ctx.tenant.id, trigger.name)
    end

    # The harness's Call step was prepared without the tenant's variables:
    # its plugin listed no texts that take them, so every run of a trigger
    # whose input held one failed `input_error`.
    test "fills the tenant's variables and secrets in its inputs", ctx do
      create_variable(ctx.tenant.id, "TRIGGER_WHO", "world")
      create_variable(ctx.tenant.id, "TRIGGER_KEY", "s3cret", secret: true)

      pipeline =
        callee(ctx, [return_step("hello ${input.who}")], %{
          parameters: [%{"name" => "who", "required" => true}, %{"name" => "key"}]
        })

      trigger =
        trigger!(ctx, pipeline, %{
          inputs: %{"who" => "{{TRIGGER_WHO}}", "key" => "{{secret.TRIGGER_KEY}}"}
        })

      assert %{outcome: :done, error: nil, exchange_id: id} = Run.run(trigger)

      # The exchange row is written after the run returns, as `rows/3` waits.
      body = fn ->
        {:ok, %{rows: rows}} =
          TrafficRepo.query("SELECT response_text_body FROM http_exchanges WHERE id = $1", [
            Ecto.UUID.dump!(id)
          ])

        rows
      end

      wait_until(fn -> body.() != [] end)
      assert body.() == [["hello world"]]
    end

    # A secret input stays a reference through the run and is filled where
    # the callee's Request step writes it upstream, as a Call's input is.
    test "a secret input reaches the callee's upstream request filled in", ctx do
      create_variable(ctx.tenant.id, "TRIGGER_TOKEN", "s3cret-at-origin", secret: true)
      origin = start_origin()

      request = %{
        "id" => "send",
        "plugin" => "request",
        "settings" => %{
          "method" => "GET",
          "url" => "http://127.0.0.1:#{origin}/trigger-secret",
          "headers" => [%{"name" => "X-Key", "value" => "${input.key}"}],
          "target" => %{"in" => "vars", "name" => "sent"},
          "as_client_id" => ctx.user.id
        }
      }

      pipeline =
        callee(ctx, [request, return_step("sent")], %{parameters: [%{"name" => "key"}]})

      trigger = trigger!(ctx, pipeline, %{inputs: %{"key" => "{{secret.TRIGGER_TOKEN}}"}})

      assert %{outcome: :done, error: nil} = Run.run(trigger)

      assert_receive {:origin_request, head}, 5_000
      assert String.downcase(head) =~ "x-key: s3cret-at-origin"
    end

    # The harness that makes a run is not a row of its own, nor is the run a
    # call: the exchange holds one row, the run pipeline's, as a request's.
    test "records one execution, the pipeline's, not called", ctx do
      pipeline = callee(ctx, [return_step("ok")])
      trigger = trigger!(ctx, pipeline)

      assert %{outcome: :done, exchange_id: id} = Run.run(trigger)

      assert [execution] = executions(ctx.tenant.id, id)
      assert execution.pipeline_id == pipeline.id
      refute PipelineExecution.called?(execution)
      refute Map.has_key?(execution.summary, "answered_by")
      assert [%{"id" => "return"}] = execution.summary["steps"]
    end

    test "records the steps of the pipeline's On error that handled a failure", ctx do
      fail = %{"id" => "boom", "plugin" => "fail", "settings" => %{"message" => "no"}}

      handle = %{
        "id" => "handle",
        "plugin" => "respond",
        "settings" => %{"status" => 200, "body" => "handled"}
      }

      pipeline = callee(ctx, [fail], %{on_error: [handle]})
      trigger = trigger!(ctx, pipeline)

      assert %{exchange_id: id} = Run.run(trigger)

      assert [execution] = executions(ctx.tenant.id, id)
      ids = Enum.map(execution.summary["steps"], & &1["id"])
      assert "boom" in ids
      assert "handle" in ids
    end

    test "a run that fails before the pipeline's steps is recorded at its revision", ctx do
      pipeline =
        callee(ctx, [return_step("${input.who}")], %{
          parameters: [%{"name" => "who", "required" => true}]
        })

      trigger = trigger!(ctx, pipeline, %{inputs: %{"who" => "{{TRIGGER_NOT_YET}}"}})

      assert %{exchange_id: id} = Run.run(trigger)

      assert [execution] = executions(ctx.tenant.id, id)
      refute execution.success
      assert execution.summary["steps"] == []
      assert is_integer(pipeline.revision)
      assert execution.pipeline_revision == pipeline.revision
    end

    test "is empty when the call returns nothing", ctx do
      trigger = trigger!(ctx, callee(ctx, [return_step("")]))
      assert %{outcome: :empty} = Run.run(trigger)
    end

    test "fails when the pipeline is disabled", ctx do
      pipeline = callee(ctx, [return_step("x")])
      trigger = trigger!(ctx, pipeline)

      pipeline
      |> Ash.Changeset.for_update(:update, %{enabled: false}, authorize?: false)
      |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

      assert %{
               outcome: :failed,
               unserved: true,
               error: "the pipeline is disabled, not served, or no longer exists"
             } =
               Run.run(trigger)
    end

    # A Lua step that keeps its call process busy for `ms` (a bounded loop:
    # the sandbox has no sleep).
    defp busy_step(ms) do
      %{
        "id" => "busy",
        "plugin" => "script",
        "timeout_ms" => 30_000,
        "settings" => %{
          "language" => "lua",
          "source" =>
            "local t = os.clock() while os.clock() - t < #{ms / 1000} do end return 'ok'",
          # To a variable: a head step, which a call with no body runs.
          "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "busy"}}]
        }
      }
    end

    test "is bounded by the trigger's timeout, not the pipeline's deadline", ctx do
      trigger =
        trigger!(
          ctx,
          callee(ctx, [busy_step(150), return_step("${var.busy}")], %{deadline_ms: 50})
        )

      assert %{outcome: :done, error: nil} = Run.run(trigger)
    end

    # A save takes no timeout under a second; the run reads the trigger it
    # is given, so a shorter one is set on the struct to spare the wait.
    test "fails when it outlasts the trigger's timeout", ctx do
      trigger =
        trigger!(ctx, callee(ctx, [busy_step(600), return_step("${var.busy}")]), %{
          timeout_ms: 1_000
        })

      assert %{outcome: :failed, error: error} = Run.run(%{trigger | timeout_ms: 150})
      assert error =~ "deadline"
    end

    # Every member reads a trigger's runs, whoever may see the recorded
    # answer unmasked.
    test "keeps a failed run's answer masked, and only its status when nothing is recorded",
         ctx do
      tenant =
        ctx.tenant
        |> Ash.Changeset.for_update(:update, %{
          mask_body_patterns: ["password=[^&]*"]
        })
        |> Ash.update!(authorize?: false)

      Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

      refuse = %{
        "id" => "refuse",
        "plugin" => "respond",
        "settings" => %{"status" => 422, "body" => "refused: user=ann&password=s3cret"}
      }

      pipeline = callee(ctx, [refuse])

      assert %{outcome: :failed, error: "422 refused: user=ann&" <> masked} =
               Run.run(trigger!(ctx, pipeline))

      refute masked =~ "s3cret"

      assert %{outcome: :failed, error: "422"} =
               Run.run(trigger!(ctx, pipeline, %{record_runs: false}))
    end

    test "records nothing with record_runs off", ctx do
      trigger = trigger!(ctx, callee(ctx, [return_step("x")]), %{record_runs: false})

      assert %{outcome: :done, exchange_id: nil} = Run.run(trigger)
      assert rows(ctx.tenant.id, trigger.name, 10) == []
    end
  end

  describe "the state" do
    test "of a trigger deleted under its runner is dropped, not kept to write again", ctx do
      trigger = trigger!(ctx, callee(ctx, [return_step("x")]))
      Ash.destroy!(trigger, authorize?: false)
      pending = State.add_started(State.empty())
      # The test log level is `:none`: let the state's warnings through.
      Logger.put_module_level(State, :warning)
      on_exit(fn -> Logger.delete_module_level(State) end)

      log =
        capture_log([level: :warning], fn ->
          assert :ok = State.flush({trigger.id, nil}, ctx.tenant.id, pending, 0, 0)
        end)

      assert log =~ "Trigger #{trigger.id} is gone"
      refute log =~ "[error]"

      assert %{rows: [[0]]} =
               Repo.query!(
                 "SELECT count(*) FROM pipeline_trigger_states WHERE trigger_id = $1",
                 [Ecto.UUID.dump!(trigger.id)]
               )
    end
  end

  defp wait_until(check, attempts \\ 800) do
    cond do
      check.() -> :ok
      attempts == 0 -> flunk("the runner never got there")
      true -> Process.sleep(5) && wait_until(check, attempts - 1)
    end
  end

  describe "Run now" do
    # A trigger that is off has no runner: Run now runs it once on this
    # node and writes its state as a runner would, so it can be tried
    # before it is switched on.
    test "runs a trigger that is off once and writes its state", ctx do
      previous = Application.get_env(:alternera, :pipeline_triggers_enabled)
      Application.put_env(:alternera, :pipeline_triggers_enabled, true)

      on_exit(fn ->
        Application.put_env(:alternera, :pipeline_triggers_enabled, previous)
      end)

      trigger = trigger!(ctx, callee(ctx, [return_step("")]), %{record_runs: false})
      refute trigger.enabled

      assert :ok = Triggers.run_now(trigger)

      wait_until(fn ->
        match?(
          {:ok, _},
          Ash.get(
            TriggerState,
            %{
              trigger_id: trigger.id,
              environment_id: Unit.live_uuid()
            },
            authorize?: false
          )
        )
      end)

      state =
        Ash.get!(
          TriggerState,
          %{
            trigger_id: trigger.id,
            environment_id: Unit.live_uuid()
          },
          authorize?: false
        )

      assert %{started: 1, failures_in_row: 0} = state
      assert state.done + state.empty == 1
      assert [_one] = state.last_runs
      refute Runner.whereis({trigger.id, nil})
    end

    # Counted as a runner counts: a failed run adds to the failures in a
    # row, a run that works ends the stretch.
    test "an off trigger's run counts its failures in a row as a runner does", ctx do
      previous = Application.get_env(:alternera, :pipeline_triggers_enabled)
      Application.put_env(:alternera, :pipeline_triggers_enabled, true)

      on_exit(fn ->
        Application.put_env(:alternera, :pipeline_triggers_enabled, previous)
      end)

      pipeline = callee(ctx, [return_step("x")])
      trigger = trigger!(ctx, pipeline, %{record_runs: false})
      :ok = State.flush({trigger.id, nil}, ctx.tenant.id, State.empty(), 4, 0)

      # One run, to the end: its state written, its key in the registry let go.
      run = fn trigger ->
        started = fn ->
          Repo.query!(
            "SELECT started FROM pipeline_trigger_states WHERE trigger_id = $1",
            [Ecto.UUID.dump!(trigger.id)]
          ).rows
        end

        was = started.()
        assert :ok = Triggers.run_now(trigger)
        wait_until(fn -> started.() != was end)

        wait_until(fn ->
          Registry.lookup(Runner.registry(), {:run_once, {trigger.id, nil}}) == []
        end)

        Ash.get!(TriggerState, %{trigger_id: trigger.id, environment_id: Unit.live_uuid()},
          authorize?: false
        )
      end

      pipeline
      |> Ash.Changeset.for_update(:update, %{enabled: false}, authorize?: false)
      |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

      assert %{failures_in_row: 5} = run.(trigger)

      # A run that works ends the stretch.
      working = trigger!(ctx, callee(ctx, [return_step("x")]), %{record_runs: false})
      :ok = State.flush({working.id, nil}, ctx.tenant.id, State.empty(), 4, 0)
      assert %{failures_in_row: 0} = run.(working)
    end

    # No max_parallel bounds an off trigger's run, so a Run now while one
    # is going (its key held here, as the run's task holds it) is refused.
    test "refuses a second run of a trigger that is off while one is going", ctx do
      previous = Application.get_env(:alternera, :pipeline_triggers_enabled)
      Application.put_env(:alternera, :pipeline_triggers_enabled, true)

      on_exit(fn ->
        Application.put_env(:alternera, :pipeline_triggers_enabled, previous)
      end)

      trigger = trigger!(ctx, callee(ctx, [return_step("")]), %{record_runs: false})
      {:ok, _owner} = Registry.register(Runner.registry(), {:run_once, {trigger.id, nil}}, nil)

      assert {:error, message} = Triggers.run_now(trigger)
      assert message =~ "still going"

      assert {:error, _none} =
               Ash.get(
                 TriggerState,
                 %{
                   trigger_id: trigger.id,
                   environment_id: Unit.live_uuid()
                 },
                 authorize?: false
               )
    end
  end

  test "with the tenant's Pipelines feature off no run is made, and Run now says why", ctx do
    previous = Application.get_env(:alternera, :pipeline_triggers_enabled)
    Application.put_env(:alternera, :pipeline_triggers_enabled, true)

    on_exit(fn ->
      Application.put_env(:alternera, :pipeline_triggers_enabled, previous)
    end)

    {:ok, trigger} = trigger(ctx, callee(ctx, [return_step("done")]), %{})

    {:ok, _} =
      Alternera.TenantFeatures.put(ctx.tenant, :pipelines, false, Alternera.SystemActor.new())

    assert {:error, "Pipelines is turned off for this tenant"} = Triggers.run_now(trigger)
  end
end
