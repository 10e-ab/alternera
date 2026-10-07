defmodule ReactiveProxy.Pipelines.StepIdsTest do
  @moduledoc """
  Every pipeline step has a step id (`Pipelines.Step`): optional on a
  write, where a step without one gets `<plugin>-<n>` counted per plugin
  across all sections; a given step id must be a slug, unique in the
  pipeline (every section, every depth). A step id is kept
  once given, through a reorder and through a client that sends the steps
  back without ids. Executions record it, interpreted and compiled; a step
  stored or compiled before step ids existed records none and shows a
  stand-in. A step may carry a description, checked on write, kept on
  export and import, and left out of what makes two steps the same.
  """
  use ReactiveProxy.DataCase, async: true

  import ExUnit.CaptureLog

  alias ReactiveProxy.Licensing
  alias ReactiveProxy.Pipelines
  alias ReactiveProxy.Pipelines.Pipeline
  alias ReactiveProxy.Pipelines.Runner
  alias ReactiveProxy.Pipelines.Step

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

  defp ids(steps), do: Enum.map(steps, & &1["id"])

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

    test "id_error/1 takes slugs of at most 64 characters, exactly" do
      assert Step.id_error("rewrite-1") == nil
      assert Step.id_error("1st") == nil
      assert Step.id_error(String.duplicate("a", 64)) == nil
      assert Step.id_error(String.duplicate("a", 65)) =~ "longer than 64"
      assert Step.id_error("Rewrite") =~ "lowercase"
      assert Step.id_error("-x") =~ "starting with"
      assert Step.id_error("a b") =~ "lowercase"
      assert Step.id_error(7) =~ "must be a string"

      assert Step.id_error("Rewrite") ==
               ~s(id "Rewrite" must be lowercase letters, digits and "-", starting with a letter or digit)
    end

    test "ids are compared exactly" do
      assert Step.default_id("rewrite", ["Rewrite-1"]) == "rewrite-1"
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

    test "assign_section_ids/2 counts and keeps ids across the sections" do
      previous = %{"on_request" => [Map.put(@header, "id", "headers")]}

      assert %{"on_request" => on_request, "on_response" => on_response} =
               Step.assign_section_ids(
                 %{"on_request" => [@append], "on_response" => [@header, @prepend]},
                 previous
               )

      # The header step moved to On response keeps its id.
      assert ids(on_request) == ["transform-1"]
      assert ids(on_response) == ["headers", "transform-2"]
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
      tenant = ReactiveProxy.TestHelpers.create_tenant()
      Licensing.put_test_override(:features, %{configuration_plugin: true})
      on_exit(fn -> Licensing.delete_test_override(:features) end)
      {:ok, tenant_id: tenant.id}
    end

    defp create_pipeline(tenant_id, on_request, on_response \\ []) do
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant_id,
        name: "with ids #{System.unique_integer([:positive])}",
        host_pattern: "ids.example.com",
        on_request: on_request,
        on_response: on_response
      })
      |> Ash.create(authorize?: false, tenant: tenant_id)
    end

    defp update_steps(pipeline, attrs) do
      pipeline
      |> Ash.Changeset.for_update(:update, attrs)
      |> Ash.update(authorize?: false, tenant: pipeline.tenant_id)
    end

    defp messages({:error, %Ash.Error.Invalid{errors: errors}}),
      do: Enum.map(errors, &Exception.message/1)

    test "a step without an id gets its default", %{tenant_id: tenant_id} do
      {:ok, pipeline} = create_pipeline(tenant_id, [@header, @append, @prepend, @timeout])

      assert ids(pipeline.on_request) == [
               "rewrite-1",
               "transform-1",
               "transform-2",
               "configuration-1"
             ]
    end

    test "defaults count across the sections", %{tenant_id: tenant_id} do
      {:ok, pipeline} = create_pipeline(tenant_id, [@header, @append, @timeout], [@prepend])

      assert ids(pipeline.on_request) == ["rewrite-1", "transform-1", "configuration-1"]
      assert ids(pipeline.on_response) == ["transform-2"]
    end

    test "a given id is kept, trimmed, and a blank one gets the default", %{
      tenant_id: tenant_id
    } do
      steps = [Map.put(@header, "id", " add-header "), Map.put(@append, "id", "  ")]
      {:ok, pipeline} = create_pipeline(tenant_id, steps)
      assert ids(pipeline.on_request) == ["add-header", "transform-1"]
    end

    test "reordering keeps the ids", %{tenant_id: tenant_id} do
      {:ok, pipeline} = create_pipeline(tenant_id, [@header, @append, @prepend])

      {:ok, reordered} =
        update_steps(pipeline, %{on_request: Enum.reverse(pipeline.on_request)})

      assert ids(reordered.on_request) == ["transform-2", "transform-1", "rewrite-1"]
    end

    test "steps sent back without ids keep theirs; a new step gets the next free number",
         %{tenant_id: tenant_id} do
      {:ok, pipeline} = create_pipeline(tenant_id, [@append, @header])

      {:ok, pipeline} =
        update_steps(pipeline, %{on_request: [Map.put(@header, "id", "head")] ++ [@append]})

      assert ids(pipeline.on_request) == ["head", "transform-1"]

      {:ok, pipeline} = update_steps(pipeline, %{on_request: [@append, @header, @prepend]})
      assert ids(pipeline.on_request) == ["transform-1", "head", "transform-2"]
    end

    test "an id that is not a slug is refused at its step", %{tenant_id: tenant_id} do
      result = create_pipeline(tenant_id, [@header, Map.put(@append, "id", "Bad Name")])
      assert {:error, _} = result
      assert [message] = messages(result)
      # A step is named by its id, even one that is refused.
      assert message =~ ~s(on_request step Bad Name: id "Bad Name" must be lowercase letters)

      too_long = Map.put(@header, "id", String.duplicate("a", 65))
      assert [message] = messages(create_pipeline(tenant_id, [too_long]))
      assert message =~ "on_request step #{too_long["id"]}: id"
      assert message =~ "longer than 64 characters"

      # One that is not a string, by its path.
      assert [message] = messages(create_pipeline(tenant_id, [Map.put(@header, "id", 7)]))
      assert message =~ "on_request step on_request/0: id 7 must be a string"
    end

    test "an id another step has is refused", %{tenant_id: tenant_id} do
      result =
        create_pipeline(tenant_id, [
          Map.put(@header, "id", "same"),
          Map.put(@append, "id", "same")
        ])

      assert [message] = messages(result)

      assert message =~
               ~s(on_request step on_request/1: id "same" is already used by on_request step on_request/0)

      # Across sections too.
      result =
        create_pipeline(tenant_id, [Map.put(@header, "id", "same")], [
          Map.put(@append, "id", "same")
        ])

      assert [message] = messages(result)

      assert message =~
               ~s(on_response step on_response/0: id "same" is already used by on_request step on_request/0)
    end

    test "an id error and a settings error are both reported", %{tenant_id: tenant_id} do
      bad = %{"plugin" => "configuration", "settings" => %{"timeout_ms" => 50}}
      result = create_pipeline(tenant_id, [bad, Map.put(@append, "id", "X")])
      messages = messages(result)
      assert Enum.any?(messages, &(&1 =~ "on_request step on_request/0:" and &1 =~ "timeout_ms"))
      assert Enum.any?(messages, &(&1 =~ ~s(on_request step X: id "X")))
    end

    test "giving a stored gated step another id or a description is not changing it",
         %{tenant_id: tenant_id} do
      {:ok, pipeline} = create_pipeline(tenant_id, [@timeout])
      Licensing.put_test_override(:features, %{configuration_plugin: false})

      [stored] = pipeline.on_request

      assert {:ok, renamed} =
               update_steps(pipeline, %{on_request: [Map.put(stored, "id", "timeouts")]})

      assert ids(renamed.on_request) == ["timeouts"]

      [stored] = renamed.on_request

      assert {:ok, described} =
               update_steps(renamed, %{
                 on_request: [Map.put(stored, "description", "Slow upstream")]
               })

      assert [%{"id" => "timeouts", "description" => "Slow upstream"}] = described.on_request

      # Changing the settings still is.
      changed = put_in(stored, ["settings", "timeout_ms"], 40_000)

      assert {:error, _} =
               capture_log_result(fn -> update_steps(described, %{on_request: [changed]}) end)
    end

    test "a description is stored trimmed; a blank one is left out; several steps may share one",
         %{tenant_id: tenant_id} do
      steps = [
        Map.put(@header, "description", "  Same text \r\n second line "),
        Map.put(@append, "description", "Same text \n second line"),
        Map.put(@prepend, "description", "   ")
      ]

      {:ok, pipeline} = create_pipeline(tenant_id, steps)

      assert Enum.map(pipeline.on_request, & &1["description"]) ==
               ["Same text \n second line", "Same text \n second line", nil]

      refute Map.has_key?(Enum.at(pipeline.on_request, 2), "description")
    end

    test "an invalid description is refused at its step, after the step's id error",
         %{tenant_id: tenant_id} do
      too_long = Map.put(@header, "description", String.duplicate("a", 501))

      assert [message] =
               messages(capture_log_result(fn -> create_pipeline(tenant_id, [too_long]) end))

      assert message =~ "on_request step on_request/0: description is longer than 500 characters"

      control = Map.put(@header, "description", "tab\there")

      assert [message] =
               messages(capture_log_result(fn -> create_pipeline(tenant_id, [control]) end))

      assert message =~
               "on_request step on_request/0: description must not contain control characters"

      both = @header |> Map.put("id", "Bad") |> Map.put("description", 7)

      assert [id_message, description_message] =
               messages(capture_log_result(fn -> create_pipeline(tenant_id, [@append, both]) end))

      assert id_message =~ ~s(on_request step Bad: id "Bad")
      assert description_message =~ "on_request step Bad: description must be a string"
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
               %{id: "add-header", path: "on_request/0", plugin: "rewrite", outcome: :applied} =
                 first,
               %{
                 id: "configuration-1",
                 path: "on_request/1",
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

    defp stored_pipeline(on_request) do
      %{
        "id" => Ecto.UUID.generate(),
        "name" => "compiled names",
        "enabled" => true,
        "priority" => 10,
        "continue" => false,
        "host_pattern" => "compiled-names.example.com",
        "conditions" => [],
        "on_request" => on_request
      }
    end

    test "executions record each step's id" do
      tenant_id = ReactiveProxy.TestHelpers.create_tenant().id

      {:ok, pipeline} =
        Pipeline
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant_id,
          name: "compiled names",
          host_pattern: "compiled-names.example.com",
          on_request: [Map.put(@header, "id", "add-header"), @timeout]
        })
        |> Ash.create(authorize?: false, tenant: tenant_id)

      stored = %{stored_pipeline(pipeline.on_request) | "id" => pipeline.id}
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
      sections =
        %{on_request: [@header]}
        |> Runner.prepare(%{})
        |> Map.update!(:on_request, fn steps -> Enum.map(steps, &Map.delete(&1, :id)) end)

      %Runner.Result{outcomes: [outcome]} =
        Runner.run_request(sections, %{headers: %{}, method: "GET"})

      refute Map.has_key?(outcome, :id)
      assert outcome.path == "on_request/0"
      assert outcome.outcome == :applied
    end

    test "a stored step without an id prepares with none" do
      %{on_request: [prepared]} = Runner.prepare(%{on_request: [@header]}, %{})
      assert prepared.id == nil

      %{on_request: [prepared]} =
        Runner.prepare(%{on_request: [Map.put(@header, "id", "x")]}, %{})

      assert prepared.id == "x"
    end
  end

  describe "failure logs" do
    defmodule Raiser do
      use ReactiveProxy.Plugin,
        id: "ids_raiser",
        name: "Raiser",
        description: "Raises in the request phase.",
        feature: nil

      def init(_settings), do: {:ok, %{}}
      def request(_request, _opts, _context), do: raise("named boom")
      def editor, do: __MODULE__
      def describe(_settings), do: "raises"
    end

    setup do
      Logger.put_module_level(Runner, :warning)
      on_exit(fn -> Logger.delete_module_level(Runner) end)
      :ok
    end

    test "name the step by its path and its id, or its plugin without one" do
      # `continue`, so the second step runs after the first one failed.
      named =
        Runner.prepare_with(Raiser, %{}, 0, %{pipeline_name: "logs"}, "explode",
          policy: :continue
        )

      unnamed =
        Runner.prepare_with(Raiser, %{}, 1, %{pipeline_name: "logs"}, nil, policy: :continue)

      log =
        capture_log(fn ->
          %Runner.Result{status: :cont, outcomes: outcomes} =
            Runner.run_request(%{on_request: [named, unnamed], name: "logs"}, %{headers: %{}})

          assert [%{id: "explode", outcome: :failed}, %{outcome: :failed} = second] = outcomes
          refute Map.has_key?(second, :id)
        end)

      assert log =~ ~s(step on_request/0 "explode" \(ids_raiser\) failed in request)
      assert log =~ ~s(step on_request/1 "ids_raiser" \(ids_raiser\) failed in request)
    end
  end
end
