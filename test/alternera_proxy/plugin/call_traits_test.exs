defmodule AlterneraProxy.Plugin.CallTraitsTest do
  @moduledoc """
  Step 0b of the plugin model: the six trait options a `call/3` plugin
  declares on `use AlterneraProxy.Plugin` (`any_phase:`, `body_required:`,
  `stoppable:`, `run_in_task:`, `body_handles:`, `exchange:`), answered by
  `Plugin.Shape.flag/4` and so by the prepared step; and the placement of a
  step whose signature touches nothing, which runs in its side's head phase.

  async: false: switches the global `:plugins` key.
  """
  use ExUnit.Case, async: false

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Plugin.Shape
  alias AlterneraProxy.Plugin.Signature

  defmodule Plain do
    use AlterneraProxy.Plugin,
      sdk: 1,
      id: "traits_plain",
      name: "Plain",
      description: "A call/3 plugin with no trait options."

    def settings_schema, do: []
    def init(settings), do: {:ok, settings}
    def describe(_settings), do: "plain"
    def editor, do: __MODULE__
    def call(_inputs, _opts, _context), do: {:ok, []}
  end

  defmodule Every do
    use AlterneraProxy.Plugin,
      sdk: 1,
      id: "traits_every",
      name: "Every",
      description: "A call/3 plugin with every trait option.",
      any_phase: true,
      body_required: true,
      stoppable: true,
      run_in_task: true,
      body_handles: true,
      exchange: true

    def settings_schema, do: []
    def init(settings), do: {:ok, settings}
    def describe(_settings), do: "every"
    def editor, do: __MODULE__
    def call(_inputs, _opts, _context), do: {:ok, []}
  end

  # Touches nothing: answers the request whatever it holds, as a static
  # Return or Respond does.
  defmodule Answers do
    use AlterneraProxy.Plugin,
      sdk: 1,
      id: "traits_answers",
      name: "Answers",
      description: "Answers 204 and touches nothing."

    def settings_schema, do: []
    def init(settings), do: {:ok, settings}
    def describe(_settings), do: "answers"
    def editor, do: __MODULE__

    def call(_inputs, _opts, _context),
      do: {:respond, %{status: 204, headers: [], body: ""}, []}
  end

  @traits [:any_phase?, :body_required?, :stoppable?, :run_in_task?, :body_handles?, :exchange?]

  defp flag(module, name), do: Shape.flag(module, name, %{}, Shape.extras(module, %{}))

  describe "the trait options" do
    test "default to false" do
      for name <- @traits, do: refute(flag(Plain, name), "#{name}")
    end

    test "answer through Shape.flag/4 when set" do
      for name <- @traits, do: assert(flag(Every, name), "#{name}")
    end

    test "are recorded in __call__/0, only the ones set" do
      assert Plain.__call__().traits == %{}
      assert map_size(Every.__call__().traits) == 6
    end

    test "exchange? is the signature's or the option's" do
      refute Signature.exchange?(Every.__signature__(%{}))
      assert flag(Every, :exchange?)
      refute flag(Plain, :exchange?)
      # With no extras the option still answers.
      assert Shape.flag(Every, :exchange?, %{}, nil)
    end

    test "the derived flags cannot be set: there is no option for them" do
      refute flag(Every, :neutral?)
      refute flag(Every, :follows?)
      refute flag(Every, :keeps_request_body?)
    end

    test "a value other than true or false is refused at compile time" do
      assert_raise ArgumentError, ~r/stoppable: must be true or false/, fn ->
        compile("""
        defmodule AlterneraProxy.Plugin.CallTraitsTest.NotBoolean do
          use AlterneraProxy.Plugin, sdk: 1, id: "nb", name: "nb", description: "nb",
            stoppable: :yes
          def init(s), do: {:ok, s}
          def call(_i, _o, _c), do: {:ok, []}
        end
        """)
      end
    end

    test "a plugin of phases may not set one" do
      assert_raise CompileError, ~r/a trait option/, fn ->
        compile("""
        defmodule AlterneraProxy.Plugin.CallTraitsTest.PhasesWithTrait do
          use AlterneraProxy.Plugin, sdk: 1, id: "pt", name: "pt", description: "pt",
            any_phase: true
          def init(s), do: {:ok, s}
          def request(r, _o, _c), do: {:ok, r}
        end
        """)
      end
    end

    test "a call/3 plugin still may not define the trait callback" do
      assert_raise CompileError, ~r/may not define stoppable\?\/1/, fn ->
        compile("""
        defmodule AlterneraProxy.Plugin.CallTraitsTest.DefinesTrait do
          use AlterneraProxy.Plugin, sdk: 1, id: "dt", name: "dt", description: "dt"
          def init(s), do: {:ok, s}
          def call(_i, _o, _c), do: {:ok, []}
          def stoppable?(_opts), do: true
        end
        """)
      end
    end
  end

  describe "a step that touches nothing" do
    test "runs in its side's head phase" do
      assert Signature.requirements(Answers.__signature__(%{})) == [:request]
      assert Shape.requirements(Answers, %{}, Shape.extras(Answers, %{})) == [:request]
    end

    test "the prepared step carries the options, and the step runs" do
      previous = Application.get_env(:alternera_proxy, :plugins)
      Application.put_env(:alternera_proxy, :plugins, [Answers, Every])

      on_exit(fn ->
        if previous,
          do: Application.put_env(:alternera_proxy, :plugins, previous),
          else: Application.delete_env(:alternera_proxy, :plugins)
      end)

      sections = %{
        before: [
          %{"id" => "every", "plugin" => "traits_every", "settings" => %{}},
          %{"id" => "answers", "plugin" => "traits_answers", "settings" => %{}}
        ],
        implementation: [%{"id" => "up", "plugin" => "upstream", "settings" => %{}}],
        after: []
      }

      p =
        Map.merge(
          %{id: "p", name: "p", tenant_id: "t"},
          Runner.prepare(sections, %{tenant_id: "t", pipeline_id: "p"})
        )

      every = Enum.find(p.flow.request, &(&1.id == "every"))

      assert %{
               exchange?: true,
               any_phase?: true,
               stoppable?: true,
               run_in_task?: true,
               body_required?: true,
               body_handles?: true
             } = every

      assert %{needs: [:request], error: nil} = Enum.find(p.flow.request, &(&1.id == "answers"))

      request = %{
        id: "r1",
        method: "GET",
        host: "h",
        url: "http://h/",
        path: "/",
        headers: %{},
        pipeline_owner: self()
      }

      result = Runner.run_request(p, request)
      outcomes = List.flatten(result.outcomes)

      assert %{outcome: :responded} = Enum.find(outcomes, &(&1.id == "answers"))
    end
  end

  defp compile(source), do: Code.compile_string(source, "call_traits_test.exs")
end
