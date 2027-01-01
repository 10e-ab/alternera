defmodule Alternera.Pipelines.PhasePlaceTest do
  @moduledoc """
  Which phases may run in the connection's own process
  (`Pipelines.PhasePlace`): only those whose every reachable step promised to
  return in time.
  """
  use ExUnit.Case, async: true

  alias Alternera.Pipelines.PhasePlace
  alias Alternera.Pipelines.PluginRegistry
  alias Alternera.Pipelines.Runner
  alias Alternera.Plugin

  @set %{
    "id" => "set",
    "plugin" => "set",
    "settings" => %{
      "values" => [%{"to" => %{"in" => "vars", "name" => "a"}, "value" => "1"}]
    }
  }
  @fail %{
    "id" => "fail",
    "plugin" => "fail",
    "settings" => %{"type" => "no", "message" => "no"}
  }
  # A pattern that may start anywhere in the text may take seconds.
  @validate %{
    "id" => "validate",
    "plugin" => "validate",
    "settings" => %{"schema" => %{"properties" => %{"a" => %{"pattern" => "a+$"}}}}
  }
  # A list may copy many values, so it promises nothing.
  @list %{
    "id" => "list",
    "plugin" => "store",
    "settings" => %{"operation" => "list", "store" => "s"}
  }

  defp pipeline(sections, more \\ %{}) do
    sections =
      Map.merge(
        %{before: [], implementation: [%{"id" => "up", "type" => "upstream"}], after: []},
        sections
      )

    %{id: "p", name: "p", tenant_id: "t"}
    |> Map.merge(Runner.prepare(sections, %{tenant_id: "t", pipeline_id: "p"}))
    |> Map.merge(more)
  end

  # Every step prepared, or the test would be about steps that never run.
  defp prepared!(pipeline) do
    for step <- Runner.steps(pipeline), do: assert(step.error == nil, inspect(step.error))
    pipeline
  end

  defp needs?(pipeline, phase), do: pipeline |> prepared!() |> PhasePlace.needs_process?(phase)

  defp transform(action),
    do: %{"id" => "t", "plugin" => "transform", "settings" => %{"actions" => [action]}}

  defp script(source),
    do: %{"id" => "s", "plugin" => "script", "settings" => %{"source" => source}}

  describe "needs_process?/2" do
    test "steps that promise to return in time need none" do
      p = pipeline(%{before: [@set, @fail], after: [@set]})
      for phase <- [:request, :response, :response_body], do: refute(needs?(p, phase))
    end

    test "a step that promises nothing needs one in the phase it runs in, not in the others" do
      p = pipeline(%{before: [@set], after: [@set, @validate]})
      assert needs?(p, :response_body)
      refute needs?(p, :response)
      refute needs?(p, :request)
    end

    test "a step that mostly answers from memory needs none" do
      steps = [
        %{
          "id" => "get",
          "plugin" => "store",
          "settings" => %{"operation" => "get", "store" => "s", "key" => "k"}
        },
        %{"id" => "auth", "plugin" => "authorize", "settings" => %{}},
        %{
          "id" => "who",
          "plugin" => "pass_client_identity",
          "settings" => %{"audience" => "api"}
        },
        %{
          "id" => "look",
          "plugin" => "resource_lookup",
          "settings" => %{
            "resource" => "finance.currency",
            "key" => "SEK",
            "target" => %{"in" => "vars", "name" => "currency"}
          }
        }
      ]

      for step <- steps, do: refute(needs?(pipeline(%{before: [step]}), :request), step["id"])
    end

    test "a Close needs one when the step it closes does" do
      closed = fn plugin, settings ->
        pipeline(%{
          before: [%{"id" => "guard", "plugin" => plugin, "settings" => settings}],
          after: [
            @set,
            %{"id" => "shut", "plugin" => "close", "settings" => %{"of" => "guard"}}
          ]
        })
      end

      breaker = closed.("circuit_breaker", %{})
      for phase <- [:request, :response], do: refute(needs?(breaker, phase))

      throttle = closed.("throttle", %{"max_concurrent" => 1})
      for phase <- [:request, :response], do: assert(needs?(throttle, phase))

      lone =
        pipeline(%{after: [%{"id" => "x", "plugin" => "close", "settings" => %{"of" => "gone"}}]})

      assert needs?(lone, :response)
    end

    test "a step turned off needs none" do
      p = pipeline(%{before: [Map.put(@list, "enabled", false)]})
      refute needs?(p, :request)
    end

    test "a step in a choice's branch or a try's catch counts" do
      choice = %{
        "id" => "c",
        "type" => "choice",
        "branches" => [
          %{
            "conditions" => [%{"type" => "path", "operator" => "equals", "pattern" => "/a"}],
            "steps" => [@list]
          }
        ],
        "otherwise" => [@set]
      }

      attempt = %{
        "id" => "y",
        "type" => "try",
        "steps" => [@fail],
        "catches" => [%{"errors" => ["no"], "steps" => [@list]}]
      }

      assert needs?(pipeline(%{before: [choice]}), :request)
      assert needs?(pipeline(%{before: [attempt]}), :request)

      harmless = put_in(choice, ["branches", Access.at(0), "steps"], [@set])
      refute needs?(pipeline(%{before: [harmless]}), :request)
    end

    test "a step of On error counts, in any phase that may fail into it" do
      p = pipeline(%{before: [@set], on_error: [@list]})
      assert needs?(p, :request)
      assert needs?(p, :response)
      refute needs?(pipeline(%{before: [@set], on_error: [@set]}), :request)
    end

    test "a call is judged by the pipeline it runs, and an unknown one needs a process" do
      call = %{
        "id" => "call",
        "plugin" => "call",
        "settings" => %{"pipeline_id" => "callee"}
      }

      caller = fn steps ->
        callee = %{pipeline(%{before: steps}) | id: "callee"}
        pipeline(%{before: [call]}, %{callees: %{targets: %{"callee" => callee}}})
      end

      refute PhasePlace.needs_process?(caller.([@set]), :request)
      assert PhasePlace.needs_process?(caller.([@list]), :request)

      assert PhasePlace.needs_process?(
               pipeline(%{before: [call]}, %{callees: %{targets: %{"callee" => :off}}}),
               :request
             )
    end

    test "a step prepared before the promise existed needs a process" do
      p = pipeline(%{before: [@set]})
      old = update_in(p.flow.request, fn steps -> Enum.map(steps, &Map.delete(&1, :inline?)) end)
      assert PhasePlace.needs_process?(old, :request)
    end

    test "Transform needs one only with a pattern a user wrote" do
      replace = %{"action" => "replace", "value" => "x"}
      regex = %{"action" => "regex_replace", "pattern" => "(a+)+b", "replacement" => "x"}

      refute needs?(pipeline(%{after: [transform(replace)]}), :response_body)
      assert needs?(pipeline(%{after: [transform(regex)]}), :response_body)
    end

    test "Validate needs one only with a pattern that may take seconds" do
      fast = put_in(@validate, ["settings", "schema"], %{"pattern" => "^a+$"})
      refute needs?(pipeline(%{after: [fast]}), :response_body)
      assert needs?(pipeline(%{after: [@validate]}), :response_body)
    end

    test "Script needs one only when it may call a pipeline" do
      refute needs?(pipeline(%{after: [script("return res.body")]}), :response_body)

      assert needs?(
               pipeline(%{after: [script("local p = pipeline; p.call('x') return res.body")]}),
               :response_body
             )
    end

    test "Transform and Map need one with a long list of actions or fields" do
      actions = fn n -> List.duplicate(%{"action" => "replace", "value" => "x"}, n) end

      transform = fn n ->
        %{"id" => "t", "plugin" => "transform", "settings" => %{"actions" => actions.(n)}}
      end

      map = fn n ->
        fields = for i <- 1..n, do: %{"to" => "f#{i}", "from" => "a"}
        # Every setting given: a step a Configuration step may fill in, whose
        # plugin decides by its settings, needs the process whatever they are.
        given = %{"each" => "$", "fields" => fields, "output" => "array", "missing" => "null"}
        %{"id" => "m", "plugin" => "map", "settings" => given}
      end

      for step <- [transform, map] do
        refute needs?(pipeline(%{after: [step.(16)]}), :response_body)
        assert needs?(pipeline(%{after: [step.(17)]}), :response_body)
      end
    end
  end

  describe "large_values?/1" do
    test "counts what the step may read beside the bodies, and not the bodies" do
      large = String.duplicate("a", Alternera.BodyStorage.inline_threshold() + 1)
      view = %{vars: %{}, steps: %{}, input: nil, context: %{}, error: nil, response_body: large}

      refute PhasePlace.large_values?(%{})
      refute PhasePlace.large_values?(%{view: view})
      assert PhasePlace.large_values?(%{view: %{view | vars: %{"v" => large}}})
      assert PhasePlace.large_values?(%{view: %{view | steps: %{"call" => %{"body" => large}}}})
      assert PhasePlace.large_values?(%{view: %{view | input: %{"i" => Enum.to_list(1..10_000)}}})
    end
  end

  describe "phase_inline?/4" do
    setup do
      {:ok, pipelines: [pipeline(%{after: [transform(%{"action" => "append", "value" => "x"})]})]}
    end

    test "takes a small plain body, not a large or a coded one", %{pipelines: pipelines} do
      large = String.duplicate("a", Alternera.BodyStorage.inline_threshold() + 1)
      inline? = &PhasePlace.phase_inline?(pipelines, :response_body, &1, nil)

      assert inline?.({"{}", nil})
      assert inline?.({"{}", "identity"})
      refute inline?.({large, nil})
      refute inline?.({"{}", "gzip"})
      refute inline?.({{:file, "/tmp/body", 10}, nil})
    end

    test "the head phase counts the body steps an inner pipeline's answer gets" do
      outer = pipeline(%{after: [@validate]})
      inner = pipeline(%{after: [@set]})
      assert PhasePlace.phase_inline?([outer], :response, nil, nil)
      refute PhasePlace.phase_inline?([outer, inner], :response, nil, nil)
    end

    test "is off where the installation says so", %{pipelines: pipelines} do
      Alternera.ScopedEnv.put_test_override(:inline_pipeline_phases, false)
      refute PhasePlace.phase_inline?(pipelines, :response_body, {"{}", nil}, nil)
    end
  end

  test "the plugins that promise to return in time" do
    promised =
      for module <- PluginRegistry.all(),
          Map.get(module.__call__().traits, :inline?) == true,
          do: module.__plugin__().id

    assert Enum.sort(promised) ==
             ~w(api_docs authorize circuit_breaker configuration fail javascript
                lua54 map pass_client_identity rate_limit resource_lookup respond return rewrite
                script serve_api set store transform validate validate_api)

    for module <- PluginRegistry.all(),
        module.__plugin__().id in promised,
        do: assert(is_boolean(Plugin.inline?(module, %{})))
  end
end
