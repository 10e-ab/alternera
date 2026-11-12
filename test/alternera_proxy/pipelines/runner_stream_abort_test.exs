defmodule AlterneraProxy.Pipelines.RunnerStreamAbortTest do
  @moduledoc """
  A streaming step's filter is aborted (`Plugin.BodyFilter.abort/2`, through
  `Runner.stream_abort/2`) when its stream ends before its finish: every
  filter of the chain when one fails at the start or on a piece, the
  failed one and those after it when one fails at the finish (the ones
  before it finished), and a held body's filter when a piece fails. A
  filter is aborted at most once, never after its finish.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Plugin.CallAdapter
  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugin.Test, as: PluginTest

  # Passes the body on; fails where its settings say; tells the test
  # process (its name in the settings) when it finishes or is aborted.
  defmodule Probe do
    use AlterneraProxy.Plugin,
      sdk: 1,
      id: "stream_abort_probe",
      name: "Abort probe",
      description: "Streams, fails where told, reports its end.",
      directional: true,
      streams: true

    @behaviour AlterneraProxy.Plugin.BodyFilter

    @impl AlterneraProxy.Plugin
    def settings_schema, do: []
    @impl AlterneraProxy.Plugin
    def describe(_settings), do: "abort probe"
    @impl AlterneraProxy.Plugin
    def editor, do: __MODULE__

    @impl AlterneraProxy.Plugin
    def init(settings) do
      {:ok,
       %{
         direction: String.to_existing_atom(settings["direction"]),
         name: settings["name"],
         fail: settings["fail"],
         to: settings["to"]
       }}
    end

    @impl AlterneraProxy.Plugin
    def signature(_settings, derived) do
      own = %{
        in: Location.own_body(Location.phase_side(derived.direction || :request)),
        path: nil
      }

      %{
        derived
        | reads: derived.reads ++ [%{location: own, at: []}],
          writes: derived.writes ++ [%{location: own, at: []}]
      }
    end

    @impl AlterneraProxy.Plugin
    def call(inputs, opts, _context) do
      # A start's inputs carry the step's signature, streamed or held.
      if opts.fail == "report", do: tell(opts, {:reads, length(inputs.signature.reads)})
      {:stream, [], {__MODULE__, opts}, []}
    end

    @impl AlterneraProxy.Plugin.BodyFilter
    def chunk(_bytes, %{fail: "chunk"}), do: {:error, "probe_failed", "told to"}
    def chunk(bytes, state), do: {:ok, bytes, state}

    @impl AlterneraProxy.Plugin.BodyFilter
    def finish(%{fail: "finish"}), do: {:error, "probe_failed", "told to"}

    def finish(state) do
      tell(state, :finished)
      {:ok, [], %{}}
    end

    @impl AlterneraProxy.Plugin.BodyFilter
    def abort(reason, state) do
      tell(state, {:aborted, reason})
      :ok
    end

    defp tell(%{to: to, name: name}, what),
      do: send(:erlang.list_to_pid(String.to_charlist(to)), {:probe, name, what})
  end

  defp to, do: self() |> :erlang.pid_to_list() |> List.to_string()

  defp step(name, fail \\ nil) do
    settings = %{"direction" => "response", "name" => name, "fail" => fail, "to" => to()}

    Probe
    |> Runner.prepare_with(settings, "on_send/0", %{pipeline_name: "x"})
    |> Map.put(:id, name)
  end

  defp filters(steps) do
    pipeline = %{id: "p", name: "x", tenant_id: nil, on_receive: [], on_send: steps}
    exchange = Map.put(Runner.exchange(nil), :response, %{status: 200, headers: %{}})
    {:stream, plan} = Runner.plan_body([pipeline], :response_body, exchange)
    {_first, filters} = Runner.stream_start(plan.filters)
    filters
  end

  defp told, do: told([])

  defp told(acc) do
    receive do
      {:probe, name, what} -> told([{name, what} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "a filter failing on a piece aborts every filter of the chain, once" do
    filters = filters([step("a"), step("b", "chunk"), step("c")])
    assert {:error, %{error: %{type: "probe_failed"}}} = Runner.stream_chunk(filters, "x")

    assert Enum.sort(told()) ==
             [
               {"a", {:aborted, "failed"}},
               {"b", {:aborted, "failed"}},
               {"c", {:aborted, "failed"}}
             ]
  end

  test "a filter failing at its finish aborts it and those after it, not those that finished" do
    filters = filters([step("a"), step("b", "finish"), step("c")])
    assert {:error, _failure} = Runner.stream_finish(filters)

    assert told() == [
             {"a", :finished},
             {"b", {:aborted, "failed"}},
             {"c", {:aborted, "failed"}}
           ]
  end

  test "stream_abort/2 aborts what the door drops; a stream that finished is not aborted" do
    filters = filters([step("a"), step("b")])
    assert :ok = Runner.stream_abort(filters, "the stream ended before its body did")

    assert told() == [
             {"a", {:aborted, "the stream ended before its body did"}},
             {"b", {:aborted, "the stream ended before its body did"}}
           ]

    filters = filters([step("a")])
    {_out, _summaries} = Runner.stream_finish(filters)
    assert told() == [{"a", :finished}]
  end

  test "held, a piece that fails aborts the filter" do
    settings = %{"direction" => "response", "name" => "h", "fail" => "chunk", "to" => to()}
    {:ok, opts} = Probe.init(settings)
    context = PluginTest.context(%{phase: :response_body, side: :response})

    assert {:error, "probe_failed", "told to"} =
             CallAdapter.run(
               Probe,
               :response_body,
               "x",
               opts,
               CallAdapter.extras(Probe, settings),
               context
             )

    assert told() == [{"h", {:aborted, "failed"}}]
  end

  test "held, a finish that fails aborts the filter" do
    settings = %{"direction" => "response", "name" => "h", "fail" => "finish", "to" => to()}
    {:ok, opts} = Probe.init(settings)
    context = PluginTest.context(%{phase: :response_body, side: :response})

    assert {:error, "probe_failed", "told to"} =
             CallAdapter.run(
               Probe,
               :response_body,
               "x",
               opts,
               CallAdapter.extras(Probe, settings),
               context
             )

    assert told() == [{"h", {:aborted, "failed"}}]
  end

  test "a streamed start reads through the step's signature, as a held one does" do
    filters([step("s", "report")])
    assert [{"s", {:reads, reads}}] = told()
    assert reads > 0
  end
end
