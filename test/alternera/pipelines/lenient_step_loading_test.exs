defmodule Alternera.Pipelines.LenientStepLoadingTest do
  @moduledoc """
  A stored step is loaded leniently: an entry or a key its plugin cannot use
  is skipped, logged and recorded on the step's outcome, and the rest of the
  step still applies, interpreted and compiled alike. A step with nothing
  usable stays unavailable. Writes stay strict: a new or changed step with a
  bad entry is refused with the plugin's message, and a stored step that is
  left as it was does not block other edits.
  """
  use Alternera.DataCase, async: true

  import ExUnit.CaptureLog
  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]

  alias Alternera.Pipelines
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.PluginRegistry
  alias Alternera.Pipelines.Runner
  alias Alternera.Plugins.Configuration
  alias Alternera.Plugins.Rewrite
  alias Alternera.Plugins.Transform

  # Stored above the pivot: the side gives it its direction.
  @rewrite %{
    "plugin" => "rewrite",
    "settings" => %{
      "rewrites" => [
        %{"type" => "headers", "set" => %{"X-Kept" => "yes"}},
        %{"type" => "prefix", "value" => "/v2"}
      ]
    }
  }

  # The settings as the runner hands them to the plugin, with the direction
  # of the step's side.
  @rewrite_settings Map.put(@rewrite["settings"], "direction", "request")

  @configuration %{
    "plugin" => "configuration",
    "settings" => %{"timeout_ms" => 60_000, "retry_policy" => "bogus"}
  }

  @continue %{"id" => "continue", "type" => "continue"}

  @request %{
    method: "GET",
    host: "api.example.com",
    path: "/",
    url: "http://api.example.com/",
    headers: %{},
    query_params: %{},
    query_string: "",
    scheme: "http",
    port: 80
  }

  describe "load/1" do
    test "Rewrite keeps the usable rewrites and names the skipped one" do
      assert {:error, _} = Rewrite.init(@rewrite_settings)

      assert {:ok, opts, [skipped]} = Rewrite.load(@rewrite_settings)
      assert [%{"type" => "headers"}] = opts.rewrites
      assert skipped =~ "rewrite 2: type must be"
    end

    test "Configuration keeps the readable overrides and names the unreadable one" do
      assert {:error, _} = Configuration.init(@configuration["settings"])

      assert {:ok, %{timeout_ms: 60_000} = opts, [skipped]} =
               Configuration.load(@configuration["settings"])

      refute Map.has_key?(opts, :retry_policy)
      assert skipped =~ ~s{retry_policy="bogus"}
    end

    test "Configuration skips an unknown key and keeps the rest" do
      assert {:ok, %{timeout_ms: 30_000}, [skipped]} =
               Configuration.load(%{"timeout_ms" => 30_000, "owner" => "team-a"})

      assert skipped =~ "owner"
    end

    test "a step with nothing usable is refused as before" do
      assert {:error, [_ | _]} =
               Rewrite.load(%{
                 "direction" => "request",
                 "rewrites" => [%{"type" => "prefix", "value" => "/v2"}]
               })

      assert {:error, [_ | _]} = Configuration.load(%{"retry_policy" => "bogus"})
      assert {:error, [_ | _]} = Rewrite.load(%{"rewrites" => []})
    end

    # A row the plugin's own check refuses (`settings_opts/1`, not the
    # schema) is skipped as the schema's are, the others kept at their
    # stored places, where their templates are.
    test "Rewrite skips a row its own check refuses and keeps the next at its stored index" do
      settings = %{
        "direction" => "request",
        "rewrites" => [
          %{"type" => "headers", "set" => %{"Bad Name" => "1"}},
          %{"type" => "headers", "set" => %{"X-Path" => "${path}"}}
        ]
      }

      assert {:error, _} = Rewrite.init(settings)
      assert {:ok, opts, [skipped]} = Rewrite.load(settings)
      assert skipped =~ "rewrite 1"
      assert [{%{"set" => %{"X-Path" => "${path}"}}, 1}] = opts.indexed
    end

    test "Transform skips a row its own check refuses and keeps the next at its stored index" do
      settings = %{
        "direction" => "request",
        "actions" => [
          %{"action" => "replace", "value" => %{"not" => "text"}},
          %{"action" => "append", "value" => "${path}"}
        ]
      }

      assert {:error, _} = Transform.init(settings)
      assert {:ok, opts, [skipped]} = Transform.load(settings)
      assert skipped =~ "action 1"
      assert [{%{"value" => "${path}"}, 1, ["value"]}] = opts.indexed
    end

    test "settings without a problem load as init/1 prepares them" do
      settings = %{
        "direction" => "request",
        "rewrites" => [%{"type" => "headers", "set" => %{"X-A" => "1"}}]
      }

      assert {:ok, opts} = Rewrite.init(settings)
      assert {:ok, ^opts, []} = Rewrite.load(settings)
    end
  end

  describe "preparing a stored step" do
    test "skips the unusable entry, logs it with the pipeline and the step, and records it" do
      # Test logging is off (`config/test.exs`); this module's warnings are
      # what is asserted.
      raise_module_level(Runner, :warning)
      raise_module_level(Runner.Prepare, :warning)

      log =
        capture_log(fn ->
          sections =
            Runner.prepare(%{flow: [@rewrite, @continue]}, %{
              pipeline_id: "p-1",
              pipeline_name: "Legacy"
            })

          assert %{flow: %{request: [step]}} = sections
          assert step.error == nil
          assert [skipped] = step.skipped
          assert skipped =~ "rewrite 2: type must be"

          pipeline = Map.merge(%{id: "p-1", name: "Legacy"}, sections)

          %Runner.Result{status: :cont, message: request, outcomes: [outcome]} =
            Runner.run_request(pipeline, @request)

          assert request.headers["X-Kept"] == "yes"
          assert outcome.outcome == :applied
          assert outcome.skipped_entries == [skipped]
        end)

      assert log =~ "Legacy"
      assert log =~ "p-1"
      assert log =~ "step before/0"
      assert log =~ "rewrite 2: type must be"
    end

    test "a step with nothing usable is unavailable" do
      capture_log(fn ->
        assert %{flow: %{request: [%{error: [_ | _]}]}} =
                 Runner.prepare(%{
                   flow: [
                     %{"plugin" => "configuration", "settings" => %{"retry_policy" => "bogus"}},
                     @continue
                   ]
                 })
      end)
    end
  end

  describe "running, compiled and interpreted alike" do
    defp stored_pipeline(tenant) do
      %{
        "id" => Ecto.UUID.generate(),
        "name" => "Has legacy entries",
        "tenant_id" => tenant,
        "enabled" => true,
        "priority" => 100,
        "continue" => false,
        "host_pattern" => "api.example.com",
        "conditions" => [],
        "on_receive" => [@rewrite, @configuration]
      }
    end

    defp atomized(pipeline) do
      %{
        id: pipeline["id"],
        name: pipeline["name"],
        priority: 100,
        continue: false,
        host_pattern: "api.example.com",
        conditions: [],
        on_receive: pipeline["on_receive"]
      }
    end

    test "the usable entries apply and the skipped ones are recorded" do
      tenant = Ecto.UUID.generate()
      pipeline = stored_pipeline(tenant)

      capture_log(fn ->
        assert {:ok, result} =
                 Pipelines.Compiler.compile_pipelines(tenant, [pipeline], version: 1)

        {compiled_request, [compiled]} = result.module_name.evaluate_cascade(@request)

        assert {:ok, interpreted_request, [interpreted]} =
                 Pipelines.Evaluator.evaluate(@request, tenant, [atomized(pipeline)],
                   compiled_version_override: 0
                 )

        for {request, matched} <- [
              {compiled_request, compiled},
              {interpreted_request, interpreted}
            ] do
          assert request.headers["X-Kept"] == "yes"
          assert matched.directives == %{timeout_ms: 60_000}

          assert [
                   %{
                     path: "on_receive/0",
                     outcome: :applied,
                     skipped_entries: [rewrite_skipped]
                   },
                   %{
                     path: "on_receive/1",
                     outcome: :applied,
                     skipped_entries: [configuration_skipped]
                   }
                 ] = matched.step_outcomes

          assert rewrite_skipped =~ "rewrite 2: type must be"
          assert configuration_skipped =~ "retry_policy"
        end

        # Alike but for the time each step took, which every run measures anew.
        assert untimed(compiled.step_outcomes) == untimed(interpreted.step_outcomes)
        assert Enum.all?(compiled.step_outcomes, &is_integer(&1.time_us))
      end)
    end
  end

  describe "writes stay strict" do
    setup do
      {:ok, tenant_id: Alternera.TestHelpers.create_tenant().id}
    end

    defp create_pipeline(tenant_id, steps) do
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant_id,
        name: "Strict #{System.unique_integer([:positive])}",
        host_pattern: "api.example.com",
        before: steps,
        implementation: [@continue]
      })
      |> Ash.create(authorize?: false, tenant: tenant_id)
    end

    defp edit(pipeline, attrs) do
      pipeline
      |> Ash.Changeset.for_update(:update, attrs)
      |> Ash.update(authorize?: false, tenant: pipeline.tenant_id)
    end

    test "a new step with a bad entry is refused with the plugin's message",
         %{tenant_id: tenant_id} do
      for step <- [@rewrite, @configuration] do
        assert {:error, error} = with_log_result(fn -> create_pipeline(tenant_id, [step]) end)
        {:error, [message]} = Pipelines.Step.normalize(step) |> elem(1) |> init_messages()
        assert Exception.message(error) =~ "before step before/0: #{message}"
      end
    end

    test "a stored step with a bad entry left as it was does not block an edit",
         %{tenant_id: tenant_id} do
      header = %{
        "plugin" => "rewrite",
        "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-A" => "1"}}]}
      }

      {:ok, pipeline} = create_pipeline(tenant_id, [header])

      {1, _} =
        from(p in "pipelines", where: p.id == type(^pipeline.id, :binary_id))
        |> Repo.update_all(set: [before: [@rewrite, header]])

      pipeline = Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: tenant_id)

      assert {:ok, %{description: "edited"}} = edit(pipeline, %{description: "edited"})

      assert {:ok, %{before: before}} =
               with_log_result(fn -> edit(pipeline, %{before: [header, @rewrite]}) end)

      # Given an id on the way, as every step without a step id is.
      assert Enum.map(before, &Map.delete(&1, "id")) == [header, @rewrite]

      changed = put_in(@rewrite, ["settings", "rewrites"], [%{"type" => "prefix"}])
      assert {:error, _} = with_log_result(fn -> edit(pipeline, %{before: [changed]}) end)
    end

    # The plugin's own refusal, given the direction the request side gives it.
    defp init_messages(%{"plugin" => id, "settings" => settings}) do
      {:ok, plugin} = PluginRegistry.fetch(id)

      if Map.get(plugin.__plugin__(), :directional, false),
        do: plugin.init(Map.put(settings, "direction", "request")),
        else: plugin.init(settings)
    end

    defp with_log_result(fun) do
      {result, _log} = with_log(fun)
      result
    end
  end

  # Time and reductions are measured, so they differ between two runs.
  defp untimed(outcomes), do: Enum.map(outcomes, &Map.drop(&1, [:time_us, :reductions]))
end
