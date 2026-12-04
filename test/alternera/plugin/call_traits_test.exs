defmodule Alternera.Plugin.CallTraitsTest do
  @moduledoc """
  The trait options a plugin declares on `use Alternera.Plugin`
  (`any_phase:`, `body_required:`, `runs_bodiless:`, `stoppable:`, `run_in_task:`,
  `body_handles:`, `exchange:`, `writes_url:`, `tenant_vars:`), answered by
  `Plugin.CallAdapter.flag/4` and so by the prepared step; and the placement of a
  step whose signature touches nothing, which runs in its side's head phase.

  async: false: switches the global `:plugins` key.
  """
  use ExUnit.Case, async: false

  alias Alternera.Pipelines.Runner
  alias Alternera.Plugin.CallAdapter
  alias Alternera.Plugin.Signature

  defmodule Plain do
    use Alternera.Plugin,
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
    use Alternera.Plugin,
      sdk: 1,
      id: "traits_every",
      name: "Every",
      description: "A call/3 plugin with every trait option.",
      any_phase: true,
      body_required: true,
      runs_bodiless: true,
      stoppable: true,
      run_in_task: true,
      body_handles: true,
      exchange: true,
      writes_url: true,
      tenant_vars: true

    def settings_schema, do: []
    def init(settings), do: {:ok, settings}
    def describe(_settings), do: "every"
    def editor, do: __MODULE__
    def call(_inputs, _opts, _context), do: {:ok, []}
  end

  # Touches nothing: answers the request whatever it holds, as a static
  # Return or Respond does.
  defmodule Answers do
    use Alternera.Plugin,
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

  @traits [
    :any_phase?,
    :body_required?,
    :runs_bodiless?,
    :stoppable?,
    :run_in_task?,
    :body_handles?,
    :exchange?,
    :writes_url?,
    :tenant_vars?
  ]

  defp flag(module, name),
    do: CallAdapter.flag(module, name, %{}, CallAdapter.extras(module, %{}))

  describe "the trait options" do
    test "default to false" do
      for name <- @traits, do: refute(flag(Plain, name), "#{name}")
    end

    test "answer through CallAdapter.flag/4 when set" do
      for name <- @traits, do: assert(flag(Every, name), "#{name}")
    end

    test "are recorded in __call__/0, only the ones set" do
      assert Plain.__call__().traits == %{}
      assert map_size(Every.__call__().traits) == 9
    end

    test "exchange? is the signature's or the option's" do
      refute Signature.exchange?(Every.__signature__(%{}))
      assert flag(Every, :exchange?)
      refute flag(Plain, :exchange?)
      # With no extras the option still answers.
      assert CallAdapter.flag(Every, :exchange?, %{}, nil)
    end

    test "the derived flags cannot be set: there is no option for them" do
      refute flag(Every, :neutral?)
      refute flag(Every, :follows?)
      refute flag(Every, :keeps_request_body?)
    end

    test "a value other than true or false is refused at compile time" do
      assert_raise ArgumentError, ~r/stoppable: must be true or false/, fn ->
        compile("""
        defmodule Alternera.Plugin.CallTraitsTest.NotBoolean do
          use Alternera.Plugin, sdk: 1, id: "nb", name: "nb", description: "nb",
            stoppable: :yes
          def init(s), do: {:ok, s}
          def call(_i, _o, _c), do: {:ok, []}
        end
        """)
      end
    end

    test "an option the macro does not know is refused at compile time" do
      assert_raise ArgumentError, ~r/unknown option\(s\) stopable:/, fn ->
        compile("""
        defmodule Alternera.Plugin.CallTraitsTest.Misspelt do
          use Alternera.Plugin, sdk: 1, id: "ms", name: "ms", description: "ms",
            stopable: true
          def init(s), do: {:ok, s}
          def call(_i, _o, _c), do: {:ok, []}
        end
        """)
      end
    end

    test "feature: is refused with why it went" do
      assert_raise ArgumentError, ~r/feature: is gone: a plugin carries no licence check/, fn ->
        compile("""
        defmodule Alternera.Plugin.CallTraitsTest.Gated do
          use Alternera.Plugin, sdk: 1, id: "gt", name: "gt", description: "gt",
            stoppable: true, feature: :metrics
          def init(s), do: {:ok, s}
          def call(_i, _o, _c), do: {:ok, []}
        end
        """)
      end
    end

    test "a plugin without call/3 is refused at compile time" do
      assert_raise CompileError, ~r/defines no call\/3/, fn ->
        compile("""
        defmodule Alternera.Plugin.CallTraitsTest.NoCall do
          use Alternera.Plugin, sdk: 1, id: "nc", name: "nc", description: "nc"
          def init(s), do: {:ok, s}
        end
        """)
      end
    end

    test "a plugin may not define what the adapter generates" do
      assert_raise CompileError, ~r/may not define templates\/1/, fn ->
        compile("""
        defmodule Alternera.Plugin.CallTraitsTest.DefinesGenerated do
          use Alternera.Plugin, sdk: 1, id: "dg", name: "dg", description: "dg"
          def init(s), do: {:ok, s}
          def call(_i, _o, _c), do: {:ok, []}
          def templates(_settings), do: []
        end
        """)
      end
    end
  end

  describe "a step that touches nothing" do
    test "runs in its side's head phase" do
      assert Signature.requirements(Answers.__signature__(%{})) == [:request]

      assert CallAdapter.requirements(Answers, %{}, CallAdapter.extras(Answers, %{})) == [
               :request
             ]
    end

    test "the prepared step carries the options, and the step runs" do
      previous = Application.get_env(:alternera, :plugins)
      Application.put_env(:alternera, :plugins, [Answers, Every])

      on_exit(fn ->
        if previous,
          do: Application.put_env(:alternera, :plugins, previous),
          else: Application.delete_env(:alternera, :plugins)
      end)

      sections = %{
        before: [
          %{"id" => "every", "plugin" => "traits_every", "settings" => %{}},
          %{"id" => "answers", "plugin" => "traits_answers", "settings" => %{}}
        ],
        implementation: [%{"id" => "up", "type" => "upstream"}],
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
               runs_bodiless?: true,
               body_handles?: true,
               tenant_vars?: true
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
