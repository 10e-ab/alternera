defmodule AlterneraProxy.Pipelines.StepEnabledTest do
  @moduledoc """
  A pipeline step can be disabled (`"enabled" => false`, `Pipelines.Step`):
  stored with that key, an enabled step without it. A disabled step never
  runs, interpreted or compiled, asks for no phase (so a disabled body step
  holds no body), and is recorded on the execution as `disabled`, whatever
  its plugin. Its settings are still checked on write; `enabled` is left out
  of `Step.definition/1`, so switching a stored gated or unknown-plugin step
  on or off keeps its exemption.
  """
  use AlterneraProxy.DataCase, async: true

  import ExUnit.CaptureLog

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Preview
  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.Step

  @header %{
    "plugin" => "rewrite",
    "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-Enabled-Test" => "1"}}]}
  }
  @append %{
    "plugin" => "transform",
    "settings" => %{"actions" => [%{"action" => "append", "value" => "!"}]}
  }
  @timeout %{"plugin" => "configuration", "settings" => %{"timeout_ms" => 30_000}}
  @continue %{"id" => "continue", "plugin" => "continue"}

  defp disabled(step), do: Map.put(step, "enabled", false)

  # The steps of a stored pipeline's Before.
  defp request_side(pipeline), do: pipeline.before

  describe "Step" do
    test "normalize/1 keeps enabled only when false, and a non-boolean for the check" do
      assert {:ok, step} = Step.normalize(Map.put(@header, "enabled", true))
      refute Map.has_key?(step, "enabled")

      assert {:ok, %{"enabled" => false}} = Step.normalize(disabled(@header))
      assert {:ok, %{"enabled" => false}} = Step.normalize(Map.put(@header, :enabled, false))
      assert {:ok, %{"enabled" => "no"}} = Step.normalize(Map.put(@header, "enabled", "no"))

      assert {:ok, step} = Step.normalize(@header)
      refute Map.has_key?(step, "enabled")
    end

    test "enabled?/1 is true unless the step says false" do
      assert Step.enabled?(@header)
      assert Step.enabled?(Map.put(@header, "enabled", true))
      refute Step.enabled?(disabled(@header))
      refute Step.enabled?(%{plugin: "rewrite", enabled: false})
    end

    test "enabled_error/1 takes booleans only" do
      assert Step.enabled_error(true) == nil
      assert Step.enabled_error(false) == nil
      assert Step.enabled_error("false") == "enabled must be true or false"
      assert Step.enabled_error(nil) == "enabled must be true or false"
    end

    test "definition/1 leaves enabled out" do
      assert Step.definition(@header |> disabled() |> Map.put("id", "x")) == @header
      assert Step.definition(%{plugin: "p", enabled: false}) == %{plugin: "p"}
    end
  end

  describe "writes" do
    setup do
      Licensing.put_test_override(:features, %{configuration_plugin: true})
      on_exit(fn -> Licensing.delete_test_override(:features) end)
      {:ok, tenant_id: AlterneraProxy.TestHelpers.create_tenant().id}
    end

    defp create_pipeline(tenant_id, steps, host \\ "enabled.example.com") do
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant_id,
        name: "enabled #{System.unique_integer([:positive])}",
        host_pattern: host,
        before: steps,
        implementation: [@continue]
      })
      |> Ash.create(authorize?: false, tenant: tenant_id)
    end

    defp update_steps(pipeline, steps) do
      pipeline
      |> Ash.Changeset.for_update(:update, %{before: steps})
      |> Ash.update(authorize?: false, tenant: pipeline.tenant_id)
    end

    defp messages({:error, %Ash.Error.Invalid{errors: errors}}),
      do: Enum.map(errors, &Exception.message/1)

    defp quietly(fun) do
      {result, _log} = with_log(fun)
      result
    end

    test "a disabled step is stored with enabled false, an enabled one without the key",
         %{tenant_id: tenant_id} do
      {:ok, pipeline} =
        create_pipeline(tenant_id, [disabled(@header), Map.put(@append, "enabled", true)])

      assert [%{"enabled" => false, "id" => "rewrite-1"}, second] = request_side(pipeline)
      refute Map.has_key?(second, "enabled")

      # Enabling it again drops the key.
      [first, second] = request_side(pipeline)
      {:ok, pipeline} = update_steps(pipeline, [Map.put(first, "enabled", true), second])
      refute Enum.any?(request_side(pipeline), &Map.has_key?(&1, "enabled"))
    end

    test "an enabled that is not a boolean is refused at its step", %{tenant_id: tenant_id} do
      result =
        quietly(fn ->
          create_pipeline(tenant_id, [@header, Map.put(@append, "enabled", "no")])
        end)

      assert [message] = messages(result)
      assert message =~ "before step before/1: enabled must be true or false"
    end

    test "a disabled step's settings are still checked", %{tenant_id: tenant_id} do
      bad = disabled(%{"plugin" => "configuration", "settings" => %{"timeout_ms" => 50}})
      result = quietly(fn -> create_pipeline(tenant_id, [bad]) end)
      assert [message] = messages(result)
      assert message =~ "before step before/0:"
      assert message =~ "timeout_ms"
    end

    test "a pipeline whose steps are all disabled is valid", %{tenant_id: tenant_id} do
      assert {:ok, pipeline} = create_pipeline(tenant_id, [disabled(@header), disabled(@append)])
      assert Enum.all?(request_side(pipeline), &(&1["enabled"] == false))
    end

    test "disabling and enabling a stored gated step is not changing it",
         %{tenant_id: tenant_id} do
      {:ok, pipeline} = create_pipeline(tenant_id, [@timeout])
      Licensing.put_test_override(:features, %{configuration_plugin: false})

      [stored] = request_side(pipeline)
      assert {:ok, off} = update_steps(pipeline, [disabled(stored)])
      assert [%{"enabled" => false, "id" => "configuration-1"}] = request_side(off)

      [stored] = request_side(off)
      assert {:ok, on} = update_steps(off, [Map.delete(stored, "enabled")])
      refute Map.has_key?(hd(request_side(on)), "enabled")

      # Changing its settings while disabled still is.
      changed = put_in(stored, ["settings", "timeout_ms"], 40_000)
      assert {:error, _} = quietly(fn -> update_steps(off, [changed]) end)

      # And a new disabled gated step is refused.
      new = disabled(put_in(@timeout, ["settings", "timeout_ms"], 45_000))
      assert {:error, _} = quietly(fn -> update_steps(on, [hd(request_side(on)), new]) end)
    end

    test "disabling a stored unknown-plugin step is not changing it", %{tenant_id: tenant_id} do
      unknown = %{"plugin" => "future_plugin", "settings" => %{"level" => 3}}
      {:ok, pipeline} = create_pipeline(tenant_id, [@header])

      {1, _} =
        from(p in "pipelines", where: p.id == type(^pipeline.id, :binary_id))
        |> Repo.update_all(set: [before: [unknown, @header]])

      pipeline = Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: tenant_id)

      assert {:ok, updated} =
               quietly(fn -> update_steps(pipeline, [disabled(unknown), @header]) end)

      assert [%{"plugin" => "future_plugin", "enabled" => false}, _header] = request_side(updated)
    end

    test "an execution records a disabled step as disabled and it does not run (interpreted)",
         %{tenant_id: tenant_id} do
      {:ok, _pipeline} =
        create_pipeline(tenant_id, [
          @header |> Map.put("id", "off") |> disabled(),
          Map.put(@timeout, "id", "on")
        ])

      {:ok, transformed, [applied]} =
        Pipelines.Engine.apply_pipelines(request("enabled.example.com"), tenant_id)

      refute Map.has_key?(transformed.headers, "X-Enabled-Test")

      assert [
               %{id: "off", path: "before/0", plugin: "rewrite", outcome: :disabled} = off,
               %{id: "on", path: "before/1", plugin: "configuration", outcome: :applied}
             ] = applied.execution_data.summary.steps

      refute Map.has_key?(off, :error)
      assert applied.execution_data.success
    end

    test "a pipeline whose steps are all disabled still matches and records",
         %{tenant_id: tenant_id} do
      {:ok, _pipeline} =
        create_pipeline(tenant_id, [disabled(@header), disabled(@append)], "all-off.example.com")

      {:ok, _transformed, [applied]} =
        Pipelines.Engine.apply_pipelines(request("all-off.example.com"), tenant_id)

      assert [%{outcome: :disabled}, %{outcome: :disabled}] = applied.execution_data.summary.steps
    end

    test "a disabled step does not run compiled either", %{tenant_id: tenant_id} do
      {:ok, pipeline} =
        create_pipeline(
          tenant_id,
          [@header |> Map.put("id", "off") |> disabled(), Map.put(@timeout, "id", "on")],
          "compiled-enabled.example.com"
        )

      stored = %{
        "id" => pipeline.id,
        "name" => pipeline.name,
        "enabled" => true,
        "priority" => 10,
        "host_pattern" => "compiled-enabled.example.com",
        "conditions" => [],
        "before" => pipeline.before,
        "implementation" => pipeline.implementation,
        "after" => pipeline.after
      }

      {:ok, _result} = Pipelines.Compiler.compile_pipelines(tenant_id, [stored], version: 1)

      {:ok, tracked, [applied]} =
        Pipelines.Engine.apply_pipelines(request("compiled-enabled.example.com"), tenant_id,
          compiled_version_override: 1
        )

      assert tracked.pipeline_evaluation_mode == :compiled
      refute Map.has_key?(tracked.headers, "X-Enabled-Test")

      assert [
               %{id: "off", plugin: "rewrite", outcome: :disabled},
               %{id: "on", plugin: "configuration", outcome: :applied}
             ] = applied.execution_data.summary.steps

      refute Runner.needs_phase?([applied], :request_body)
    end
  end

  describe "runner" do
    test "a disabled step is prepared without its plugin and asks for no phase" do
      off = Runner.prepare(%{on_receive: [@append |> Map.put("id", "x") |> disabled()]}, %{})

      assert %{
               flow: %{
                 request: [
                   %{disabled: true, id: "x", plugin: "transform", module: nil} = prepared
                 ]
               }
             } =
               off

      assert prepared.needs == []
      refute Runner.needs_phase?([off], :request_body)

      on = Runner.prepare(%{on_receive: [@append]}, %{})
      assert Runner.needs_phase?([on], :request_body)
    end

    test "a disabled body step does not run in its body phase" do
      sections = Runner.prepare(%{on_receive: [disabled(@append)]}, %{})

      assert %Runner.Result{status: :cont, body: "body", outcomes: [[]], content_type: nil} =
               Runner.run_body([sections], :request_body, "body")

      assert %Runner.Result{
               status: :cont,
               directives: %{},
               outcomes: [%{outcome: :disabled, path: "on_receive/0"}]
             } = Runner.run_request(sections, %{headers: %{}, method: "GET"})
    end

    test "disabled wins over unknown, unlicensed and refused settings, and logs nothing" do
      Licensing.put_test_override(:features, %{configuration_plugin: false})
      on_exit(fn -> Licensing.delete_test_override(:features) end)

      steps = [
        disabled(%{"plugin" => "future_plugin", "settings" => %{}}),
        disabled(@timeout),
        disabled(%{"plugin" => "rewrite", "settings" => %{"rewrites" => "nope"}})
      ]

      log =
        capture_log(fn ->
          prepared = Runner.prepare(%{on_receive: steps}, %{pipeline_name: "quiet"})

          %Runner.Result{status: :cont, outcomes: outcomes} =
            Runner.run_request(prepared, %{headers: %{}, method: "GET"})

          assert Enum.map(outcomes, & &1.outcome) == [:disabled, :disabled, :disabled]
          assert Enum.all?(outcomes, &is_nil(&1.error))
        end)

      refute log =~ "quiet"
    end
  end

  describe "preview" do
    test "lists a disabled step as disabled and runs only the enabled ones" do
      exchange = %{
        id: "019a0000-0000-7000-8000-000000000002",
        tenant_id: "00000000-0000-0000-0000-000000000000",
        method: "POST",
        url: "https://preview.example.com/",
        request_headers: %{"content-type" => "text/plain"},
        request_text_body: "body",
        request_body_size: 4,
        status_code: 200,
        response_headers: %{},
        response_text_body: "ok"
      }

      pipeline = %{
        id: "p",
        name: "preview",
        tenant_id: "00000000-0000-0000-0000-000000000000",
        host_pattern: "preview.example.com",
        conditions: [],
        on_receive: [disabled(@header), disabled(@append), @timeout]
      }

      Licensing.put_test_override(:features, %{configuration_plugin: true})
      on_exit(fn -> Licensing.delete_test_override(:features) end)

      result =
        Preview.run(pipeline, exchange, body_transformations_enabled: true, body_cap: 1_000)

      assert [%{outcome: :disabled}, %{outcome: :disabled}, %{outcome: :applied}] =
               result.request_outcomes

      refute Map.has_key?(result.request.after.headers, "X-Enabled-Test")
      assert result.directives == %{timeout_ms: 30_000}
      assert result.bodies.request == nil
    end
  end

  defp request(host) do
    %{
      host: host,
      method: "GET",
      path: "/",
      url: "https://#{host}/",
      headers: %{"host" => host},
      query_string: "",
      scheme: "https",
      port: 443,
      request_id: "enabled-#{System.unique_integer([:positive])}"
    }
  end
end
