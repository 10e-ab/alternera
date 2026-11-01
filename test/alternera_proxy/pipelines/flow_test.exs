defmodule AlterneraProxy.Pipelines.FlowTest do
  @moduledoc """
  A pipeline's sections (spec 056, slice S1): Before, Implementation and
  After, plus On error. Implementation is one pivot step (`continue` or
  `upstream`, alone or alone in a Try) or the pipeline's own steps.
  `Flow.split/1` gives the runner's view (request side, pivot, own steps,
  response side); `Flow.from_legacy/3` converts the shape pipelines had
  before (`on_receive`, `on_send`, `continue`) with the migration's table;
  `Flow.from_list/1` cuts one list with a pivot in it into the sections.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Plugins.Script.Reads

  defp step(id, plugin \\ "rewrite"), do: %{"id" => id, "plugin" => plugin, "settings" => %{}}
  defp continue(id \\ "next"), do: %{"id" => id, "plugin" => "continue"}
  defp upstream(id \\ "upstream"), do: %{"id" => id, "plugin" => "upstream"}

  defp sections(before, implementation, after_nodes),
    do: %{"before" => before, "implementation" => implementation, "after" => after_nodes}

  describe "keys/0" do
    test "the three sections and On error" do
      assert Flow.keys() == [:before, :implementation, :after, :on_error]
      assert Flow.step_keys() == [:before, :implementation, :after]
    end
  end

  describe "split/1" do
    test "a Continue: Before is the request side, After the response side" do
      assert %{
               request: [%{"id" => "a"}, %{"id" => "b"}],
               pivot: %{kind: :continue, id: "next", in_try: nil},
               own: [],
               response: [%{"id" => "c"}]
             } = Flow.split(sections([step("a"), step("b")], [continue()], [step("c")]))
    end

    test "an Upstream" do
      assert %{request: [], pivot: %{kind: :upstream, id: "up"}, response: [%{"id" => "c"}]} =
               Flow.split(sections([], [upstream("up")], [step("c")]))
    end

    test "own steps: no pivot, the steps are the implementation's" do
      own = [step("x", "script")]

      assert %{request: [%{"id" => "a"}], pivot: nil, own: ^own, response: [%{"id" => "c"}]} =
               Flow.split(sections([step("a")], own, [step("c")]))
    end

    test "nothing at all" do
      assert %{request: [], pivot: nil, own: [], response: []} = Flow.split(%{})
    end

    test "a pivot alone in a Try keeps the Try as its in_try" do
      try_node = %{
        "type" => "try",
        "id" => "wrap",
        "steps" => [continue()],
        "catches" => [%{"errors" => ["*"], "steps" => [step("shape", "script")]}]
      }

      assert %{pivot: %{kind: :continue, id: "next", in_try: %{"id" => "wrap"}}, own: []} =
               Flow.split(sections([], [try_node], []))
    end

    test "a disabled pivot is no pivot: the implementation is its own steps" do
      implementation = [Map.put(continue(), "enabled", false)]

      assert %{pivot: nil, own: ^implementation} =
               Flow.split(sections([], implementation, []))
    end

    test "atom keys and prepared (atom-keyed) nodes split the same way" do
      assert %{request: [%{id: "a"}], pivot: %{kind: :continue}, response: [%{id: "c"}]} =
               Flow.split(%{
                 before: [%{id: "a", plugin: "rewrite"}],
                 implementation: [%{id: "next", plugin: "continue"}],
                 after: [%{id: "c"}]
               })
    end
  end

  describe "pivot?/1 and pivot_kind/1" do
    test "the two pivot plugins" do
      assert Flow.pivot?(continue())
      assert Flow.pivot?(upstream())
      refute Flow.pivot?(step("a"))
      assert Flow.pivot_kind([continue()]) == :continue
      assert Flow.pivot_kind(sections([], [upstream()], [])) == :upstream
      assert Flow.pivot_kind([step("a")]) == nil
      assert Flow.pivot_kind(nil) == nil
    end
  end

  describe "from_list/1" do
    test "cuts at the pivot" do
      assert %{
               "before" => [%{"id" => "a"}],
               "implementation" => [%{"id" => "next"}],
               "after" => [%{"id" => "c"}]
             } = Flow.from_list([step("a"), continue(), step("c")])
    end

    test "a list without a pivot is all implementation" do
      list = [step("a"), step("b")]
      assert %{"before" => [], "implementation" => ^list, "after" => []} = Flow.from_list(list)
    end
  end

  describe "from_legacy/3 (the migration table)" do
    setup do
      {:ok, recv: [step("recv-1")], send: [step("send-1")], on_error: [step("err-1", "respond")]}
    end

    test "continue: true → Before on_receive, Implementation [Continue], After on_send", ctx do
      legacy = %{
        "on_receive" => ctx.recv,
        "on_send" => ctx.send,
        "on_error" => ctx.on_error,
        "continue" => true
      }

      for upstream? <- [true, false] do
        assert %{
                 "before" => [%{"id" => "recv-1"}],
                 "implementation" => [%{"id" => "continue", "plugin" => "continue"}],
                 "after" => [%{"id" => "send-1"}],
                 "on_error" => on_error
               } = Flow.from_legacy(legacy, upstream?)

        assert on_error == ctx.on_error
      end
    end

    test "continue: false on a site with an upstream → Implementation [Upstream]", ctx do
      legacy = %{"on_receive" => ctx.recv, "on_send" => ctx.send, "continue" => false}

      assert %{
               "before" => [%{"id" => "recv-1"}],
               "implementation" => [%{"id" => "upstream", "plugin" => "upstream"}],
               "after" => [%{"id" => "send-1"}],
               "on_error" => []
             } = Flow.from_legacy(legacy, true)
    end

    test "continue: false on an answer-only site → on_receive is the implementation", ctx do
      legacy = %{"on_receive" => ctx.recv, "on_send" => ctx.send, "continue" => false}

      assert %{
               "before" => [],
               "implementation" => [%{"id" => "recv-1"}],
               "after" => [%{"id" => "send-1"}]
             } = Flow.from_legacy(legacy, false)
    end

    test "a missing continue reads as false; atom keys are read too", ctx do
      assert %{"before" => [%{"id" => "recv-1"}], "implementation" => [%{"plugin" => "upstream"}]} =
               Flow.from_legacy(%{on_receive: ctx.recv}, true)
    end

    test "the pivot's id does not collide with a step's" do
      legacy = %{
        "on_receive" => [step("continue"), step("continue-1")],
        "on_send" => [],
        "continue" => true
      }

      assert %{"implementation" => [%{"plugin" => "continue", "id" => id}]} =
               Flow.from_legacy(legacy, true)

      refute id in ["continue", "continue-1"]
    end

    test "empty old lists still get the pivot, so the pipeline forwards as before" do
      assert %{"implementation" => [%{"plugin" => "continue"}]} =
               Flow.from_legacy(%{"continue" => true}, false)

      assert %{"implementation" => [%{"plugin" => "upstream"}]} = Flow.from_legacy(%{}, true)
      assert %{"implementation" => []} = Flow.from_legacy(%{}, false)
    end

    test "Script.Reads.call_targets/1 reads direct and pcall calls, each once" do
      source = ~s"""
      pipeline.call("a", {x = 1})
      local ok, r = pcall(pipeline.call, "b", {x = 1})
      pcall( pipeline.call , 'c')
      pipeline.call("a")
      pipeline.call(name)
      pcall(pipeline.call, name)
      """

      assert Reads.call_targets(source) == ["a", "b", "c"]
    end

    test "call_targets/1 names a Call step's pipeline and a literal pipeline.call" do
      nodes = [
        %{"id" => "c", "plugin" => "call", "settings" => %{"pipeline_id" => " abc "}},
        %{
          "id" => "s",
          "plugin" => "script",
          "settings" => %{
            "source" => ~s|pipeline.call("Tax") pipeline.call('Fee') pipeline.call(x)|
          }
        }
      ]

      assert Flow.call_targets(nodes) == ["abc", "Tax", "Fee"]
    end

    test "a map that already has sections passes through" do
      shaped = %{
        "before" => [],
        "implementation" => [continue()],
        "after" => [],
        "on_error" => []
      }

      assert Flow.from_legacy(shaped, true) == shaped
    end

    test "legacy?/1 tells the old shape from the new" do
      assert Flow.legacy?(%{"on_receive" => []})
      assert Flow.legacy?(%{continue: true})
      refute Flow.legacy?(%{"implementation" => []})
      refute Flow.legacy?(%{"before" => [], "on_error" => []})
    end
  end

  describe "defaults" do
    test "default_sections/1 by site" do
      assert %{"implementation" => [%{"plugin" => "upstream"}], "before" => [], "after" => []} =
               Flow.default_sections(:forward)

      assert %{"implementation" => [%{"plugin" => "continue"}]} = Flow.default_sections(:reverse)
      assert %{"implementation" => []} = Flow.default_sections(:answer_only)
    end

    test "default?/1 tells an untouched default from edited sections" do
      assert Flow.default?(Flow.default_sections(:forward))
      assert Flow.default?(%{})
      refute Flow.default?(sections([step("a")], [upstream()], []))
      refute Flow.default?(sections([], [continue()], []))
      refute Flow.default?(sections([], [step("x", "script")], []))
    end
  end

  describe "side_of/2" do
    test "names the side a top-level node stands on" do
      pipeline = sections([step("a")], [continue()], [step("c")])
      assert Flow.side_of(pipeline, "a") == :request
      assert Flow.side_of(pipeline, "next") == :pivot
      assert Flow.side_of(pipeline, "c") == :response
      assert Flow.side_of(sections([], [step("x")], []), "x") == :implementation
    end

    test "a step nested in a container takes its container's side" do
      choice = %{
        "type" => "choice",
        "id" => "pick",
        "branches" => [%{"when" => [], "steps" => [step("deep")]}]
      }

      assert Flow.side_of(sections([], [continue()], [choice]), "deep") == :response
    end
  end

  describe "flatten_sided/1" do
    test "every node with its path and side" do
      pipeline =
        sections([step("a")], [upstream()], [step("c")])
        |> Map.put("on_error", [step("e", "respond")])

      assert [
               {%{"id" => "a"}, "before/0", :request},
               {%{"id" => "upstream"}, "implementation/0", :pivot},
               {%{"id" => "c"}, "after/0", :response},
               {%{"id" => "e"}, "on_error/0", :on_error}
             ] = Flow.flatten_sided(pipeline)

      assert [{_, "implementation/0", :implementation}] =
               Flow.flatten_sided(sections([], [step("x")], []))
    end
  end

  describe "direction/1" do
    test "a side's direction" do
      assert Flow.direction(:request) == "request"
      assert Flow.direction(:implementation) == "answer"
      assert Flow.direction(:response) == "response"
      assert Flow.direction(:on_error) == nil
    end
  end
end
