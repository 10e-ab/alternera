defmodule AlterneraProxy.Pipelines.StepIdsTest do
  @moduledoc """
  Every pipeline step has a step id (`Pipelines.Step`): optional on a
  write, where a step without one gets `<plugin>-<n>` counted per plugin
  across the sections and On error; a given step id must be a slug, unique
  in the pipeline (the sections and On error, every depth). A step id is kept
  once given, through a reorder and through a client that sends the steps
  back without ids. Executions record it, interpreted and compiled; a step
  stored or compiled before step ids existed records none and shows a
  stand-in. A step may carry a description, checked on write, kept on
  export and import, and left out of what makes two steps the same.
  """
  use AlterneraProxy.DataCase, async: true

  import ExUnit.CaptureLog

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.Step
  alias AlterneraProxy.Plugin.StepOutputs

  @header %{
    "plugin" => "rewrite",
    "settings" => %{"rewrites" => [%{"type" => "headers", "add" => %{"X-Named" => "1"}}]}
  }
  @append %{
    "plugin" => "transform",
    "settings" => %{"actions" => [%{"action" => "append", "value" => "!"}]}
  }
  @prepend %{
    "plugin" => "transform",
    "settings" => %{"actions" => [%{"action" => "prepend", "value" => ">"}]}
  }
  @timeout %{"plugin" => "configuration", "settings" => %{"timeout_ms" => 30_000}}
  @continue %{"id" => "continue", "type" => "continue"}

  defp ids(steps), do: Enum.map(steps, & &1["id"])

  # The steps before and after the pivot of a stored pipeline.
  defp request_side(pipeline), do: pipeline.before
  defp response_side(pipeline), do: pipeline.after

  describe "Step.default_id/2 and Step.assign_ids/2" do
    test "count per plugin" do
      assert ids(Step.assign_ids([@header, @append, @prepend, @header])) ==
               ["rewrite-1", "transform-1", "transform-2", "rewrite-2"]
    end

    test "take the smallest number no step uses, filling gaps" do
      assert Step.default_id("rewrite", ["rewrite-1", "rewrite-3"]) == "rewrite-2"
      assert Step.default_id("rewrite", ["rewrite-2"]) == "rewrite-1"
      assert Step.default_id("rewrite", ["transform-1"]) == "rewrite-1"

      steps = [Map.put(@header, "id", "rewrite-2"), @header, @header]
      assert ids(Step.assign_ids(steps)) == ["rewrite-2", "rewrite-1", "rewrite-3"]
    end

    test "keep the ids steps have" do
      steps = [Map.put(@append, "id", "transform-1"), @append, Map.put(@header, "id", "mine")]
      assert ids(Step.assign_ids(steps)) == ["transform-1", "transform-2", "mine"]
    end

    test "give a step without an id the id of an identical previous step no other step has" do
      previous = [Map.put(@header, "id", "headers"), Map.put(@append, "id", "suffix")]

      # Reordered and sent back without ids.
      assert ids(Step.assign_ids([@append, @header], previous)) == ["suffix", "headers"]

      # An id already given in the list is not taken twice.
      steps = [Map.put(@timeout, "id", "headers"), @header]
      assert ids(Step.assign_ids(steps, previous)) == ["headers", "rewrite-1"]

      # Changed settings: a new step, a new id.
      changed =
        put_in(@append, ["settings", "actions"], [%{"action" => "append", "value" => "?"}])

      assert ids(Step.assign_ids([changed], previous)) == ["transform-1"]
    end

    test "make a plugin id that is not a slug one" do
      assert Step.default_id("_Old_Plugin", []) == "old-plugin-1"
      assert Step.default_id("", []) == "step-1"
    end

    test "display_id/2 stands <plugin>-<position> in for a missing id" do
      assert Step.display_id(@header, 3) == "rewrite-3"
      assert Step.display_id(Map.put(@header, "id", "x"), 3) == "x"
      assert Step.display_id(%{plugin: "transform", id: "  "}, 1) == "transform-1"
    end

    test "id_error/1 takes letters, digits, - and _, at most 64 characters, exactly" do
      assert Step.id_error("rewrite-1") == nil
      assert Step.id_error("1st") == nil
      assert Step.id_error("Rewrite") == nil
      assert Step.id_error("store_Rates-2") == nil
      assert Step.id_error(String.duplicate("a", 64)) == nil
      assert Step.id_error(String.duplicate("a", 65)) =~ "longer than 64"
      assert Step.id_error("-x") =~ "starting with"
      assert Step.id_error("_x") =~ "starting with"
      # A `.` starts the path in `${steps.<id>.body}`; a space ends nothing well.
      assert Step.id_error("a b") =~ "letters, digits"
      assert Step.id_error(7) =~ "must be a string"

      assert Step.id_error("store.rate") ==
               ~s(id "store.rate" must be letters, digits, "-" and "_", starting with a letter or digit)
    end

    test "a template reads an id with uppercase letters and _, and stops at the dot" do
      assert StepOutputs.template_refs("${steps.store_Rates.body.EUR}") ==
               [{"store_Rates", "body"}]
    end

    test "ids are compared regardless of case" do
      assert Step.default_id("rewrite", ["Rewrite-1"]) == "rewrite-2"
      assert Step.id_taken?("rewrite", MapSet.new(["Rewrite"]))
      refute Step.id_taken?("rewrite-1", ["Rewrite"])
    end

    test "a stored id comes back only when no node took it in another case" do
      previous = %{"before" => [%{"plugin" => "rewrite", "id" => "Fetch", "config" => %{}}]}

      lists = %{
        "before" => [
          %{"plugin" => "transform", "id" => "fetch", "config" => %{}},
          %{"plugin" => "rewrite", "config" => %{}}
        ]
      }

      assert %{"before" => [%{"id" => "fetch"}, %{"id" => id}]} =
               Step.assign_flow_ids(lists, previous)

      refute String.downcase(id) == "fetch"
    end

    test "description_error/1 takes free text of at most 500 characters, line breaks allowed" do
      assert Step.description_error("Tags staging traffic") == nil
      assert Step.description_error("two\nlines") == nil
      assert Step.description_error("Ünïcödé ✓") == nil
      assert Step.description_error(String.duplicate("é", 500)) == nil
      assert Step.description_error(String.duplicate("a", 501)) =~ "longer than 500 characters"
      assert Step.description_error("a\tb") =~ "control characters"
      assert Step.description_error("a\u0000b") =~ "control characters"
      assert Step.description_error(<<0xFF>>) =~ "not valid UTF-8"
      assert Step.description_error(7) == "description must be a string"
    end

    test "normalize/1 trims a description, drops a blank one and turns CR LF into LF" do
      assert {:ok, step} = Step.normalize(Map.put(@header, "description", "  a\r\nb\rc  "))
      assert step["description"] == "a\nb\nc"
      assert Step.description(step) == "a\nb\nc"

      assert {:ok, step} = Step.normalize(Map.put(@header, :description, "   "))
      refute Map.has_key?(step, "description")
      assert Step.description(step) == nil
    end

    test "definition/1 leaves out the step id and the description" do
      step = @header |> Map.put("id", "x") |> Map.put("description", "y")
      assert Step.definition(step) == @header
      assert Step.definition(%{plugin: "p", id: "x", description: "y"}) == %{plugin: "p"}
    end

    test "assign_flow_ids/2 counts and keeps ids across the sections and On error" do
      previous = %{"before" => [Map.put(@header, "id", "headers")]}

      assert %{"after" => after_steps, "on_error" => on_error} =
               Step.assign_flow_ids(
                 %{"after" => [@append], "on_error" => [@header, @prepend]},
                 previous
               )

      # The header step moved to On error keeps its id.
      assert ids(after_steps) == ["transform-1"]
      assert ids(on_error) == ["headers", "transform-2"]
    end

    test "assign_ids/2 reaches the steps inside containers" do
      choice = %{
        "type" => "choice",
        "branches" => [%{"when" => [], "steps" => [@header]}],
        "otherwise" => [@append]
      }

      assert [%{"id" => "choice-1"} = assigned, %{"id" => "rewrite-2"}] =
               Step.assign_ids([choice, @header])

      assert [%{"steps" => [%{"id" => "rewrite-1"}]}] = assigned["branches"]
      assert [%{"id" => "transform-1"}] = assigned["otherwise"]
    end

    test "assign_ids/2 matches a previous step whatever its description" do
      previous = [@header |> Map.put("id", "headers") |> Map.put("description", "old")]
      steps = [Map.put(@header, "description", "new")]
      assert [%{"id" => "headers", "description" => "new"}] = Step.assign_ids(steps, previous)
    end
  end

  describe "writes" do
    setup do
      tenant = AlterneraProxy.TestHelpers.create_tenant()
      Licensing.put_test_override(:features, %{configuration_plugin: true})
      on_exit(fn -> Licensing.delete_test_override(:features) end)
      {:ok, tenant_id: tenant.id}
    end

    defp create_pipeline(tenant_id, request, response \\ []) do
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant_id,
        name: "with ids #{System.unique_integer([:positive])}",
        host_pattern: "ids.example.com",
        before: request,
        implementation: [@continue],
        after: response
      })
      |> Ash.create(authorize?: false, tenant: tenant_id)
    end

    # `request:` holds the steps of Before.
    defp update_steps(pipeline, %{request: request}) do
      pipeline
      |> Ash.Changeset.for_update(:update, %{before: request})
      |> Ash.update(authorize?: false, tenant: pipeline.tenant_id)
    end

    defp messages({:error, %Ash.Error.Invalid{errors: errors}}),
      do: Enum.map(errors, &Exception.message/1)

    test "a step without an id gets its default", %{tenant_id: tenant_id} do
      {:ok, pipeline} = create_pipeline(tenant_id, [@header, @append, @prepend, @timeout])

      assert ids(request_side(pipeline)) == [
               "rewrite-1",
               "transform-1",
               "transform-2",
               "configuration-1"
             ]
    end

    test "defaults count across the sides", %{tenant_id: tenant_id} do
      {:ok, pipeline} = create_pipeline(tenant_id, [@header, @append, @timeout], [@prepend])

      assert ids(request_side(pipeline)) == ["rewrite-1", "transform-1", "configuration-1"]
      assert ids(response_side(pipeline)) == ["transform-2"]
    end

    test "a given id is kept, trimmed, and a blank one gets the default", %{
      tenant_id: tenant_id
    } do
      steps = [Map.put(@header, "id", " add-header "), Map.put(@append, "id", "  ")]
      {:ok, pipeline} = create_pipeline(tenant_id, steps)
      assert ids(request_side(pipeline)) == ["add-header", "transform-1"]
    end

    test "reordering keeps the ids", %{tenant_id: tenant_id} do
      {:ok, pipeline} = create_pipeline(tenant_id, [@header, @append, @prepend])

      {:ok, reordered} =
        update_steps(pipeline, %{request: Enum.reverse(request_side(pipeline))})

      assert ids(request_side(reordered)) == ["transform-2", "transform-1", "rewrite-1"]
    end

    test "steps sent back without ids keep theirs; a new step gets the next free number",
         %{tenant_id: tenant_id} do
      {:ok, pipeline} = create_pipeline(tenant_id, [@append, @header])

      {:ok, pipeline} =
        update_steps(pipeline, %{request: [Map.put(@header, "id", "head")] ++ [@append]})

      assert ids(request_side(pipeline)) == ["head", "transform-1"]

      {:ok, pipeline} = update_steps(pipeline, %{request: [@append, @header, @prepend]})
      assert ids(request_side(pipeline)) == ["transform-1", "head", "transform-2"]
    end

    test "an id that is not a slug is refused at its step", %{tenant_id: tenant_id} do
      result = create_pipeline(tenant_id, [@header, Map.put(@append, "id", "Bad Name")])
      assert {:error, _} = result
      assert [message] = messages(result)
      # A step is named by its id, even one that is refused.
      assert message =~ ~s(before step Bad Name: id "Bad Name" must be letters, digits)

      too_long = Map.put(@header, "id", String.duplicate("a", 65))
      assert [message] = messages(create_pipeline(tenant_id, [too_long]))
      assert message =~ "before step #{too_long["id"]}: id"
      assert message =~ "longer than 64 characters"

      # One that is not a string, by its path.
      assert [message] = messages(create_pipeline(tenant_id, [Map.put(@header, "id", 7)]))
      assert message =~ "before step before/0: id 7 must be a string"
    end

    test "an id another step has is refused", %{tenant_id: tenant_id} do
      result =
        create_pipeline(tenant_id, [
          Map.put(@header, "id", "same"),
          Map.put(@append, "id", "same")
        ])

      assert [message] = messages(result)

      assert message =~
               ~s(before step before/1: id "same" is already used by before step before/0)

      # Across the pivot too.
      result =
        create_pipeline(tenant_id, [Map.put(@header, "id", "same")], [
          Map.put(@append, "id", "same")
        ])

      assert [message] = messages(result)

      assert message =~
               ~s(after step after/0: id "same" is already used by before step before/0)

      # Whatever the case: `Same` reads as `same`.
      result =
        create_pipeline(tenant_id, [
          Map.put(@header, "id", "same"),
          Map.put(@append, "id", "Same")
        ])

      assert [message] = messages(result)

      assert message =~
               ~s(before step before/1: id "Same" is already used by before step before/0)
    end

    test "an id with uppercase letters and _ is kept as written", %{tenant_id: tenant_id} do
      assert {:ok, pipeline} = create_pipeline(tenant_id, [Map.put(@header, "id", "store_Rates")])
      assert [%{"id" => "store_Rates"}] = pipeline.before
    end

    test "an id error and a settings error are both reported", %{tenant_id: tenant_id} do
      bad = %{"plugin" => "configuration", "settings" => %{"timeout_ms" => 50}}
      result = create_pipeline(tenant_id, [bad, Map.put(@append, "id", "x.y")])
      messages = messages(result)
      assert Enum.any?(messages, &(&1 =~ "before step before/0:" and &1 =~ "timeout_ms"))
      assert Enum.any?(messages, &(&1 =~ ~s(before step x.y: id "x.y")))
    end

    test "giving a stored gated step another id or a description is not changing it",
         %{tenant_id: tenant_id} do
      {:ok, pipeline} = create_pipeline(tenant_id, [@timeout])
      Licensing.put_test_override(:features, %{configuration_plugin: false})

      [stored] = request_side(pipeline)

      assert {:ok, renamed} =
               update_steps(pipeline, %{request: [Map.put(stored, "id", "timeouts")]})

      assert ids(request_side(renamed)) == ["timeouts"]

      [stored] = request_side(renamed)

      assert {:ok, described} =
               update_steps(renamed, %{
                 request: [Map.put(stored, "description", "Slow upstream")]
               })

      assert [%{"id" => "timeouts", "description" => "Slow upstream"}] = request_side(described)

      # Changing the settings still is.
      changed = put_in(stored, ["settings", "timeout_ms"], 40_000)

      assert {:error, _} =
               capture_log_result(fn -> update_steps(described, %{request: [changed]}) end)
    end

    test "a description is stored trimmed; a blank one is left out; several steps may share one",
         %{tenant_id: tenant_id} do
      steps = [
        Map.put(@header, "description", "  Same text \r\n second line "),
        Map.put(@append, "description", "Same text \n second line"),
        Map.put(@prepend, "description", "   ")
      ]

      {:ok, pipeline} = create_pipeline(tenant_id, steps)

      assert Enum.map(request_side(pipeline), & &1["description"]) ==
               ["Same text \n second line", "Same text \n second line", nil]

      refute Map.has_key?(Enum.at(request_side(pipeline), 2), "description")
    end

    test "an invalid description is refused at its step, after the step's id error",
         %{tenant_id: tenant_id} do
      too_long = Map.put(@header, "description", String.duplicate("a", 501))

      assert [message] =
               messages(capture_log_result(fn -> create_pipeline(tenant_id, [too_long]) end))

      assert message =~ "before step before/0: description is longer than 500 characters"

      control = Map.put(@header, "description", "tab\there")

      assert [message] =
               messages(capture_log_result(fn -> create_pipeline(tenant_id, [control]) end))

      assert message =~
               "before step before/0: description must not contain control characters"

      both = @header |> Map.put("id", "bad.id") |> Map.put("description", 7)

      assert [id_message, description_message] =
               messages(capture_log_result(fn -> create_pipeline(tenant_id, [@append, both]) end))

      assert id_message =~ ~s(before step bad.id: id "bad.id")
      assert description_message =~ "before step bad.id: description must be a string"
    end

    test "executions record each step's id, not its description (interpreted)",
         %{tenant_id: tenant_id} do
      described = @header |> Map.put("id", "add-header") |> Map.put("description", "Adds")
      {:ok, _pipeline} = create_pipeline(tenant_id, [described, @timeout])

      request = %{
        host: "ids.example.com",
        method: "GET",
        path: "/",
        url: "https://ids.example.com/",
        headers: %{},
        query_string: "",
        request_id: "ids-#{System.unique_integer([:positive])}"
      }

      {:ok, _transformed, [applied]} = Pipelines.Engine.apply_pipelines(request, tenant_id)

      assert [
               %{id: "add-header", path: "before/0", plugin: "rewrite", outcome: :applied} =
                 first,
               %{
                 id: "configuration-1",
                 path: "before/1",
                 plugin: "configuration",
                 outcome: :applied
               }
             ] = applied.execution_data.summary.steps

      refute Map.has_key?(first, :description)
    end
  end

  # The result of `fun`, its log (the refusal's warning) captured.
  defp capture_log_result(fun) do
    {result, _log} = with_log(fun)
    result
  end

  describe "compiled" do
    setup do
      Licensing.put_test_override(:features, %{configuration_plugin: true})
      on_exit(fn -> Licensing.delete_test_override(:features) end)
      :ok
    end

    defp request do
      %{
        method: "GET",
        path: "/",
        host: "compiled-names.example.com",
        headers: %{"host" => "compiled-names.example.com"},
        query_string: "",
        scheme: "http",
        port: 80
      }
    end

    defp stored_pipeline(sections) do
      %{
        "id" => Ecto.UUID.generate(),
        "name" => "compiled names",
        "enabled" => true,
        "priority" => 10,
        "host_pattern" => "compiled-names.example.com",
        "conditions" => []
      }
      |> Map.merge(sections)
    end

    test "executions record each step's id" do
      tenant_id = AlterneraProxy.TestHelpers.create_tenant().id

      {:ok, pipeline} =
        Pipeline
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant_id,
          name: "compiled names",
          host_pattern: "compiled-names.example.com",
          before: [Map.put(@header, "id", "add-header"), @timeout],
          implementation: [@continue]
        })
        |> Ash.create(authorize?: false, tenant: tenant_id)

      stored = %{
        stored_pipeline(%{
          "before" => pipeline.before,
          "implementation" => pipeline.implementation,
          "after" => pipeline.after
        })
        | "id" => pipeline.id
      }

      {:ok, _result} = Pipelines.Compiler.compile_pipelines(tenant_id, [stored], version: 1)

      {:ok, tracked, [applied]} =
        Pipelines.Engine.apply_pipelines(request(), tenant_id, compiled_version_override: 1)

      assert tracked.pipeline_evaluation_mode == :compiled

      assert [
               %{id: "add-header", plugin: "rewrite", outcome: :applied},
               %{id: "configuration-1", plugin: "configuration", outcome: :applied}
             ] = applied.execution_data.summary.steps
    end

    test "steps prepared before step ids existed record none, but their path" do
      prepared =
        %{before: [@header], implementation: [@continue]}
        |> Runner.prepare(%{})
        |> update_in([:flow, :request], fn steps -> Enum.map(steps, &Map.delete(&1, :id)) end)

      %Runner.Result{outcomes: [outcome]} =
        Runner.run_request(prepared, %{headers: %{}, method: "GET"})

      refute Map.has_key?(outcome, :id)
      assert outcome.path == "before/0"
      assert outcome.outcome == :applied
    end

    test "a stored step without an id prepares with none" do
      %{flow: %{request: [prepared]}} = Runner.prepare(%{before: [@header]}, %{})
      assert prepared.id == nil

      %{flow: %{request: [prepared]}} =
        Runner.prepare(%{before: [Map.put(@header, "id", "x")]}, %{})

      assert prepared.id == "x"
    end
  end

  # The failure-log assertion (a failed step is logged by its path and its
  # id) lives in `runner_failure_test.exs`: it needs the Runner's module log
  # level, which is global, and this file is async.
end
