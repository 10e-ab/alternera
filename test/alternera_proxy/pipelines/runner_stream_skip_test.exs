defmodule AlterneraProxy.Pipelines.RunnerStreamSkipTest do
  @moduledoc """
  A streaming step (`use AlterneraProxy.Plugin, streams: true`) whose start
  sets the content type and whose finish skips: the type stays in both
  walks, held and streamed, and the outcome is skipped and records it. A
  filter that skips passed its input on unchanged, a `Plugin.BodyFilter`
  rule the kit checks by comparing bytes.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugin.Test, as: PluginTest

  # Labels the body's content type at its start; at its finish it skips
  # when the body did not begin with `{`, and otherwise wraps it.
  defmodule Labeler do
    use AlterneraProxy.Plugin,
      sdk: 1,
      id: "stream_labeler",
      name: "Labeler",
      description: "Labels the content type, then skips what is not an object.",
      directional: true,
      streams: true

    @behaviour AlterneraProxy.Plugin.BodyFilter

    @impl true
    def settings_schema,
      do: [%{key: "direction", type: :enum, required: true, values: ["request", "response"]}]

    @impl true
    def init(%{"direction" => direction} = settings) do
      {:ok, %{direction: String.to_existing_atom(direction), mangle?: settings["mangle"] == true}}
    end

    @impl true
    def describe(_settings), do: "labeler"
    @impl true
    def editor, do: __MODULE__

    @impl AlterneraProxy.Plugin
    def signature(_settings, derived) do
      side = Location.phase_side(derived.direction || :request)
      own = %{location: %{in: Location.own_body(side), path: nil}, at: []}
      header = %{location: %{in: :"#{side}_headers", name: "content-type"}, at: []}

      %{
        derived
        | reads: derived.reads ++ [own],
          writes: derived.writes ++ [own, header]
      }
    end

    @impl true
    def call(_inputs, opts, _context) do
      side = Location.phase_side(opts.direction)
      type = {%{in: :"#{side}_headers", name: "Content-Type"}, "application/x-labeled"}
      {:stream, [], {__MODULE__, %{seen: [], mangle?: opts.mangle?}}, [type]}
    end

    @impl AlterneraProxy.Plugin.BodyFilter
    def chunk(bytes, state) do
      out = if state.mangle?, do: String.upcase(bytes), else: bytes
      {:ok, out, %{state | seen: [state.seen, bytes]}}
    end

    @impl AlterneraProxy.Plugin.BodyFilter
    def finish(%{seen: seen}) do
      case IO.iodata_to_binary(seen) do
        "{" <> _rest -> {:ok, "!", %{labeled: true}}
        _other -> {:skip, [], :not_an_object}
      end
    end
  end

  defp step(settings \\ %{"direction" => "response"}) do
    Labeler
    |> Runner.prepare_with(settings, "on_send/0", %{pipeline_name: "x"})
    |> Map.put(:id, "label")
  end

  defp pipeline(step), do: %{id: "p", name: "x", tenant_id: nil, on_receive: [], on_send: [step]}

  defp exchange,
    do: Map.put(Runner.exchange(nil), :response, %{status: 200, headers: %{}})

  defp streamed(pipeline, body) do
    {:stream, plan} = Runner.plan_body([pipeline], :response_body, exchange(), "text/plain")
    {first, filters} = Runner.stream_start(plan.filters)
    {middle, filters} = Runner.stream_chunk(filters, body)
    {last, summaries} = Runner.stream_finish(filters)
    [[outcome]] = Runner.stream_outcomes(plan.outcomes, summaries)

    %{
      out: IO.iodata_to_binary([first, middle, last]),
      content_type: plan.content_type,
      outcome: outcome
    }
  end

  defp held(pipeline, body) do
    result = Runner.run_body([pipeline], :response_body, body, "text/plain", exchange())
    [[outcome]] = result.outcomes
    %{out: result.body, content_type: result.content_type, outcome: outcome}
  end

  test "a skip at the finish keeps the start's content type, held and streamed" do
    p = pipeline(step())

    for walk <- [streamed(p, "plain text"), held(p, "plain text")] do
      assert walk.content_type == "application/x-labeled"
      assert %{outcome: :skipped, summary: summary} = walk.outcome
      assert summary == %{reason: :not_an_object, content_type: "application/x-labeled"}
    end

    assert streamed(p, "plain text").out == "plain text"
    assert held(p, "plain text").out in ["plain text", {:inline, "plain text"}]
  end

  test "a finish that applies keeps the type too, held and streamed" do
    p = pipeline(step())
    streamed = streamed(p, "{}")
    held = held(p, "{}")

    assert streamed.content_type == "application/x-labeled"
    assert held.content_type == "application/x-labeled"
    assert streamed.outcome.outcome == :streamed
    assert held.outcome.outcome == :applied
    assert streamed.out == "{}!"
    assert held.out in ["{}!", {:inline, "{}!"}]
  end

  test "the kit tells a filter whose skip changed the body" do
    {:ok, keeps} = Labeler.init(%{"direction" => "response"})
    {:ok, mangles} = Labeler.init(%{"direction" => "response", "mangle" => true})

    assert PluginTest.skip_passes_through?(Labeler, keeps, "plain text")
    refute PluginTest.skip_passes_through?(Labeler, mangles, "plain text")
    # It does not skip: the rule says nothing about it.
    assert PluginTest.skip_passes_through?(Labeler, mangles, "{}")
  end
end
