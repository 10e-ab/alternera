defmodule Alternera.Pipelines.TriggerEnvironmentsTest do
  @moduledoc """
  A trigger runs in each place it lists (`Triggers.Unit`): Live
  (`runs_in_live`) and the environments in `environment_ids`, each with a
  state of its own and the pipeline that environment serves. What a save
  refuses, a run in an environment, deleting one, and triggers moved by
  name.

  async: false — runs go through `Proxy.ForwardCall`, whose handler and the
  application's recorder write in shared sandbox mode.
  """
  use ExUnit.Case, async: false

  import Alternera.PipelineFactory, only: [insert_pipeline: 1]
  import Alternera.TestHelpers

  require Ash.Query

  alias Alternera.Licensing
  alias Alternera.Monitoring.SystemNotifications
  alias Alternera.Pipelines.Engine
  alias Alternera.Pipelines.Store
  alias Alternera.Pipelines.Store.Limits
  alias Alternera.Pipelines.Store.Scope
  alias Alternera.Pipelines.Store.Sweeper
  alias Alternera.Pipelines.Trigger
  alias Alternera.Pipelines.Triggers
  alias Alternera.Pipelines.Triggers.Lease
  alias Alternera.Pipelines.Triggers.Run
  alias Alternera.Pipelines.Triggers.State
  alias Alternera.Pipelines.Triggers.Transfer
  alias Alternera.Pipelines.Triggers.Unit
  alias Alternera.Pipelines.TriggerState
  alias Alternera.Testing.Environment
  alias Alternera.TrafficRepo

  @moduletag timeout: 60_000

  setup do
    checkout_proxy_repos!()
    licence(true)
    on_exit(fn -> Licensing.delete_test_override(:features) end)

    tenant = create_tenant()
    user = create_proxy_user(tenant, %{pipelines_may_act_as: true})
    ctx = %{tenant: tenant, user: user}

    ctx
    |> Map.put(:dev, environment!(ctx, "Dev", :saves))
    |> Map.put(:qa, environment!(ctx, "QA", :saves))
  end

  defp licence(enabled?) do
    Licensing.put_test_override(
      :features,
      Map.merge(Map.new(Licensing.configured_features()), %{environments: enabled?})
    )
  end

  defp environment!(ctx, name, source) do
    Environment
    |> Ash.Changeset.for_create(:create, %{name: name, source: source}, tenant: ctx.tenant.id)
    |> Ash.create!(authorize?: false)
  end

  defp remote!(ctx, name) do
    Environment
    |> Ash.Changeset.for_create(
      :create,
      %{name: name, source: :releases, location: :remote, git_branch: "release/#{name}"},
      tenant: ctx.tenant.id
    )
    |> Ash.create!(authorize?: false)
  end

  defp callee(ctx) do
    insert_pipeline(%{
      tenant_id: ctx.tenant.id,
      name: "consumer #{System.unique_integer([:positive])}",
      host_pattern: "queue.invalid",
      enabled: true,
      private: true,
      before: [],
      implementation: [
        %{"id" => "return", "plugin" => "return", "settings" => %{"value" => ""}}
      ],
      after: []
    })
  end

  defp trigger(ctx, attrs) do
    Trigger
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: ctx.tenant.id,
          name: "s#{System.unique_integer([:positive])}",
          pipeline_id: callee(ctx).id,
          proxy_user_id: ctx.user.id,
          mode: :interval,
          interval_ms: 60_000
        },
        attrs
      ),
      authorize?: false
    )
    |> Ash.create(authorize?: false)
  end

  defp trigger!(ctx, attrs \\ %{}) do
    {:ok, trigger} = trigger(ctx, attrs)
    trigger
  end

  defp error_text({:error, %{errors: errors}}),
    do: Enum.map_join(errors, "; ", &Exception.message/1)

  defp state(trigger_id, environment_id) do
    Ash.get(
      TriggerState,
      %{trigger_id: trigger_id, environment_id: environment_id || Unit.live_uuid()},
      authorize?: false
    )
  end

  defp with_triggers_running(fun) do
    previous = Application.get_env(:alternera, :pipeline_triggers_enabled)
    Application.put_env(:alternera, :pipeline_triggers_enabled, true)

    try do
      fun.()
    after
      Application.put_env(:alternera, :pipeline_triggers_enabled, previous)
    end
  end

  defp exchange_environments(tenant_id, name, attempts \\ 100) do
    {:ok, %{rows: rows}} =
      TrafficRepo.query(
        "SELECT environment_id FROM http_exchanges WHERE tenant_id = $1 AND url LIKE $2",
        [Ecto.UUID.dump!(tenant_id), "http://#{Run.host()}%/" <> name]
      )

    if rows == [] and attempts > 0 do
      Process.sleep(20)
      exchange_environments(tenant_id, name, attempts - 1)
    else
      Enum.map(rows, fn [id] -> id && Ecto.UUID.load!(id) end)
    end
  end

  defp wait_until(fun, attempts \\ 250) do
    cond do
      fun.() -> :ok
      attempts == 0 -> flunk("condition not met")
      true -> Process.sleep(20) && wait_until(fun, attempts - 1)
    end
  end

  describe "the places a trigger runs in" do
    test "are Live alone by default", ctx do
      trigger = trigger!(ctx)
      assert trigger.runs_in_live
      assert trigger.environment_ids == []
      assert Unit.environments(trigger) == [nil]
    end

    test "are Live and the environments it lists, or those alone", ctx do
      both = trigger!(ctx, %{environment_ids: [ctx.dev.id, ctx.qa.id]})
      assert Unit.environments(both) == [nil, ctx.dev.id, ctx.qa.id]

      only = trigger!(ctx, %{runs_in_live: false, environment_ids: [ctx.dev.id]})
      assert Unit.environments(only) == [ctx.dev.id]
    end

    test "are Live alone without the environments licence", ctx do
      trigger = trigger!(ctx, %{environment_ids: [ctx.dev.id]})
      licence(false)
      assert Unit.environments(trigger) == [nil]

      only = %{trigger | runs_in_live: false}
      assert Unit.environments(only) == []
    end

    test "each has a unit and a state key of its own", ctx do
      trigger = trigger!(ctx, %{environment_ids: [ctx.dev.id]})
      assert Unit.of(trigger) == {trigger.id, nil}
      assert Unit.of(Unit.put(trigger, ctx.dev.id)) == {trigger.id, ctx.dev.id}
      assert Unit.environment(Unit.put(trigger, ctx.dev.id)) == ctx.dev.id
    end
  end

  describe "a save" do
    test "refuses environments without the licence", ctx do
      licence(false)

      {result, _log} =
        ExUnit.CaptureLog.with_log(fn -> trigger(ctx, %{environment_ids: [ctx.dev.id]}) end)

      assert error_text(result) =~ "environments licence"
    end

    test "refuses another tenant's environment", ctx do
      other = create_tenant()
      theirs = environment!(%{tenant: other}, "Theirs", :saves)

      {result, _log} =
        ExUnit.CaptureLog.with_log(fn -> trigger(ctx, %{environment_ids: [theirs.id]}) end)

      assert error_text(result) =~ "not an environment of the tenant"
    end

    test "refuses an environment on another installation: its triggers run there", ctx do
      prod = remote!(ctx, "Prod")

      {result, _log} =
        ExUnit.CaptureLog.with_log(fn ->
          trigger(ctx, %{environment_ids: [ctx.dev.id, prod.id]})
        end)

      assert error_text(result) =~ "Prod runs on another installation"
    end

    test "keeps an environment it runs in from turning remote", ctx do
      trigger!(ctx, %{environment_ids: [ctx.qa.id]})

      assert {:error, error} =
               ctx.qa
               |> Ash.Changeset.for_update(
                 :update,
                 %{location: :remote, git_branch: "release/qa"},
                 tenant: ctx.tenant.id
               )
               |> Ash.update(authorize?: false)

      assert Exception.message(error) =~ "it is the environment of 1 trigger here"
    end

    test "counts a trigger's runs at once in every place it runs", ctx do
      # 7 at once in three places is 21, past the default cap of 20.
      {result, _log} =
        ExUnit.CaptureLog.with_log(fn ->
          trigger(ctx, %{
            enabled: true,
            max_parallel: 7,
            environment_ids: [ctx.dev.id, ctx.qa.id]
          })
        end)

      assert error_text(result) =~ "would run 21 at once"

      assert {:ok, _two_places} =
               trigger(ctx, %{enabled: true, max_parallel: 7, environment_ids: [ctx.dev.id]})
    end
  end

  describe "a run in an environment" do
    test "keeps that environment's state, and records the exchange there", ctx do
      with_triggers_running(fn ->
        trigger = trigger!(ctx, %{environment_ids: [ctx.dev.id]})

        assert :ok = Triggers.run_now(trigger, ctx.dev.id)

        wait_until(fn -> match?({:ok, _}, state(trigger.id, ctx.dev.id)) end)
        assert {:ok, %{started: 1}} = state(trigger.id, ctx.dev.id)
        assert {:error, _none} = state(trigger.id, nil)

        assert exchange_environments(ctx.tenant.id, trigger.name) == [ctx.dev.id]

        assert {:ok, states} =
                 Triggers.states(ctx.tenant.id, environment_id: ctx.dev.id, authorize?: false)

        assert %{started: 1} = states[trigger.id]
        assert {:ok, live} = Triggers.states(ctx.tenant.id, authorize?: false)
        refute Map.has_key?(live, trigger.id)
      end)
    end

    test "is refused in an environment of another tenant", ctx do
      with_triggers_running(fn ->
        trigger = trigger!(ctx)
        other = create_tenant()
        theirs = environment!(%{tenant: other}, "Theirs", :saves)

        {result, _log} =
          ExUnit.CaptureLog.with_log(fn -> Triggers.run_now(trigger, theirs.id) end)

        assert {:error, message} = result
        assert message =~ "not an environment of the tenant"
        assert {:error, _none} = state(trigger.id, theirs.id)
      end)
    end

    test "is refused without the environments licence", ctx do
      with_triggers_running(fn ->
        trigger = trigger!(ctx, %{environment_ids: [ctx.dev.id]})
        licence(false)

        {result, _log} =
          ExUnit.CaptureLog.with_log(fn -> Triggers.run_now(trigger, ctx.dev.id) end)

        assert {:error, message} = result
        assert message =~ "environments licence"
      end)
    end

    test "fails as unserved when the environment does not serve the pipeline", ctx do
      trigger = trigger!(ctx, %{environment_ids: [ctx.dev.id]})

      # A set without the trigger's pipeline (a release that left it out).
      assert {:ok, prepared} =
               Engine.served_set(ctx.tenant.id, ctx.dev.id)

      assert Enum.any?(prepared, &(to_string(&1.id) == to_string(trigger.pipeline_id)))

      other = Unit.put(trigger, ctx.dev.id)
      gone = %{other | pipeline_id: Ecto.UUID.generate()}

      {result, _log} = ExUnit.CaptureLog.with_log(fn -> Run.run(gone) end)
      assert %{outcome: :failed, unserved: true} = result
    end
  end

  describe "deleting an environment" do
    test "takes it off its triggers and deletes their state there", ctx do
      trigger = trigger!(ctx, %{environment_ids: [ctx.dev.id, ctx.qa.id]})
      dev_unit = {trigger.id, ctx.dev.id}
      qa_unit = {trigger.id, ctx.qa.id}
      :ok = State.flush(dev_unit, ctx.tenant.id, State.add_started(State.empty()), 0, 0)
      :ok = State.flush(qa_unit, ctx.tenant.id, State.add_started(State.empty()), 0, 0)

      ExUnit.CaptureLog.with_log(fn ->
        :ok = Ash.destroy!(ctx.dev, authorize?: false, tenant: ctx.tenant.id)
      end)

      assert {:ok, reread} = Ash.get(Trigger, trigger.id, authorize?: false)
      assert reread.environment_ids == [ctx.qa.id]
      assert {:error, _none} = state(trigger.id, ctx.dev.id)
      assert {:ok, _kept} = state(trigger.id, ctx.qa.id)
    end

    test "a runner still going there writes no state and takes no lease", ctx do
      trigger = trigger!(ctx, %{environment_ids: [ctx.dev.id]})
      unit = {trigger.id, ctx.dev.id}

      ExUnit.CaptureLog.with_log(fn ->
        :ok = Ash.destroy!(ctx.dev, authorize?: false, tenant: ctx.tenant.id)
      end)

      assert :ok = State.flush(unit, ctx.tenant.id, State.add_started(State.empty()), 0, 0)
      assert :held = Lease.acquire(unit, ctx.tenant.id, :a@host)
      assert {:error, _none} = state(trigger.id, ctx.dev.id)

      # Live's state is written as always.
      assert {:ok, :free} = Lease.acquire({trigger.id, nil}, ctx.tenant.id, :a@host)
      assert {:ok, _live} = state(trigger.id, nil)
    end

    test "resolves the failing notices its triggers raised there", ctx do
      trigger = trigger!(ctx, %{environment_ids: [ctx.dev.id]})
      dev = Unit.notice_reference({trigger.id, ctx.dev.id})
      live = Unit.notice_reference({trigger.id, nil})

      for reference <- [dev, live] do
        SystemNotifications.upsert(reference, :warning, "Trigger failing", "failing",
          tenant_id: ctx.tenant.id,
          category: :system
        )
      end

      ExUnit.CaptureLog.with_log(fn ->
        :ok = Ash.destroy!(ctx.dev, authorize?: false, tenant: ctx.tenant.id)
      end)

      assert SystemNotifications.fetch_active(dev, tenant_id: ctx.tenant.id) == nil
      refute SystemNotifications.fetch_active(live, tenant_id: ctx.tenant.id) == nil
    end
  end

  describe "a trigger moved by name" do
    test "names its environments, and Live only when it does not run there", ctx do
      trigger = trigger!(ctx, %{runs_in_live: false, environment_ids: [ctx.qa.id, ctx.dev.id]})
      plain = trigger!(ctx)
      names = %{ctx.dev.id => "Dev", ctx.qa.id => "QA"}

      doc = Transfer.document(trigger, %{}, names)
      assert doc["environments"] == ["Dev", "QA"]
      assert doc["runs_in_live"] == false

      plain_doc = Transfer.document(plain, %{}, names)
      refute Map.has_key?(plain_doc, "environments")
      refute Map.has_key?(plain_doc, "runs_in_live")
    end

    test "arrives in the environments of the same names, dropping the others", ctx do
      pipeline = callee(ctx)

      doc =
        ctx
        |> trigger!(%{pipeline_id: pipeline.id, environment_ids: [ctx.dev.id]})
        |> Transfer.document(%{}, %{ctx.dev.id => "Dev"})
        |> Map.put("name", "moved")
        |> Map.put("environments", ["Dev", "Gone"])
        |> Map.put("runs_in_live", false)

      ExUnit.CaptureLog.with_log(fn ->
        assert [{:created, "moved"}] =
                 Transfer.write(
                   pipeline.id,
                   [doc],
                   ctx.tenant.id,
                   create_user(%{current_tenant_id: ctx.tenant.id})
                 )
      end)

      [moved] =
        Trigger
        |> Ash.Query.filter(tenant_id == ^ctx.tenant.id and name == "moved")
        |> Ash.read!(authorize?: false)

      assert moved.environment_ids == [ctx.dev.id]
      refute moved.runs_in_live
      refute moved.enabled
    end
  end

  describe "the sweep of cache containers" do
    test "drops an environment's entries of a version that environment no longer serves",
         ctx do
      pipeline = callee(ctx)
      key = Scope.environment(ctx.tenant.id, ctx.dev.id)
      old = {:private, to_string(pipeline.id), "old-version", "c"}
      :ok = Store.put(key, old, "k", "v", limits: Limits.new(%{}))
      assert {:ok, "v", _meta} = Store.get(key, old, "k")

      :ok = Sweeper.sweep_loaded_versions([ctx.tenant.id])
      assert :miss = Store.get(key, old, "k")
    end
  end
end
