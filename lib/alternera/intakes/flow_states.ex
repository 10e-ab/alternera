defmodule Alternera.Intakes.FlowStates do
  @moduledoc """
  How far each flow of a spec or a request has come, by the pipeline it names.
  Naming a pipeline says nothing of whether it works, so the word follows what
  has been shown:

    * `:not_built`: the flow names no pipeline.
    * `:built`: every enabled test of the pipeline passed when it last ran, and
      there is at least one; or a request that is linked to the pipeline, or
      names it on a flow, has been marked as built.
    * `:being_built`: neither, and a request on its way holds a draft of it.
    * `:named`: neither, and nobody is changing it.

  A pipeline that is built stays so while a request holds a draft of it: what
  runs is what was proven.

  The tests are read without a policy within the tenant, as a spec's proof is
  (`Specs.Reading`); a draft's request is named only to who may read it.
  """

  require Ash.Query
  require Logger

  alias Alternera.Intakes.Drafts
  alias Alternera.Intakes.Intake
  alias Alternera.Intakes.IntakeLink
  alias Alternera.Landscape.FlowPath
  alias Alternera.Testing.PipelineTest
  alias Alternera.Testing.PipelineTests

  @type state :: :not_built | :named | :being_built | :built

  @typedoc """
  One pipeline: how many enabled tests it has and how many passed, and the
  request whose draft of it is being built (`%{id, title}`), if any.
  """
  @type entry :: %{
          state: state(),
          tests: non_neg_integer(),
          passed: non_neg_integer(),
          request: %{id: String.t(), title: String.t()} | nil
        }

  @none %{state: :not_built, tests: 0, passed: 0, request: nil}

  @doc """
  The state of every pipeline that `flows` name, by its id; `of/2` picks a
  flow's. What cannot be read is logged and left out, so a flow is never said
  to be further than what was read shows.
  """
  @spec read(String.t(), term(), [map()] | nil) :: %{String.t() => entry()}
  def read(tenant_id, actor, flows) do
    case for(flow <- List.wrap(flows), FlowPath.named?(flow), uniq: true, do: flow["pipeline_id"]) do
      [] ->
        %{}

      ids ->
        tests = tests(tenant_id, ids)
        marked = marked_built(tenant_id, ids)
        drafts = drafts(tenant_id, actor, ids)
        Map.new(ids, &{&1, entry(Map.get(tests, &1, []), &1 in marked, drafts[&1])})
    end
  end

  @doc "A flow's entry among `states` (`read/3`)."
  @spec of(map(), %{String.t() => entry()}) :: entry()
  def of(flow, states) do
    if FlowPath.named?(flow),
      do: Map.get(states, flow["pipeline_id"], %{@none | state: :named}),
      else: @none
  end

  @doc "A state in the words the screens and the tools say it with."
  @spec word(state()) :: String.t()
  def word(:not_built), do: "Not built"
  def word(:named), do: "Pipeline named"
  def word(:being_built), do: "Being built"
  def word(:built), do: "Built"

  @doc "How many of its tests pass, in a sentence; nil for a flow without a pipeline."
  @spec proof(entry()) :: String.t() | nil
  def proof(%{state: :not_built}), do: nil
  def proof(%{state: :built, tests: 0}), do: "The request that made it is marked as built."
  def proof(%{tests: 0}), do: "It has no test yet. Nothing shows yet that it works."

  def proof(%{tests: tests, passed: passed}) do
    pass =
      if tests == 1,
        do: "#{passed} of 1 test passes.",
        else: "#{passed} of #{tests} tests pass."

    if passed == 0, do: pass <> " Nothing shows yet that it works.", else: pass
  end

  defp entry(outcomes, marked?, request) do
    tests = length(outcomes)
    passed = Enum.count(outcomes, &(&1 == :passed))

    state =
      cond do
        (tests > 0 and passed == tests) or marked? -> :built
        request != nil -> :being_built
        true -> :named
      end

    %{state: state, tests: tests, passed: passed, request: request}
  end

  # The latest outcome of each enabled test, by pipeline.
  defp tests(tenant_id, ids) do
    PipelineTest
    |> Ash.Query.filter(pipeline_id in ^ids and enabled == true and is_nil(request_draft_id))
    |> Ash.Query.select([:id, :pipeline_id])
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, []} ->
        %{}

      {:ok, tests} ->
        latest = PipelineTests.latest_results(ids, tenant_id)
        Enum.group_by(tests, &to_string(&1.pipeline_id), &get_in(latest, [&1.id, :outcome]))

      {:error, error} ->
        Logger.error("Intakes: the tests of #{inspect(ids)} were not read: #{inspect(error)}")
        %{}
    end
  end

  # The pipelines a request that was built links to or names on a flow. Built
  # once is enough: one being built again is still what the last build made.
  defp marked_built(tenant_id, ids) do
    linked =
      IntakeLink
      |> Ash.Query.filter(kind == :pipeline and target_id in ^ids and intake.build_number > 0)
      |> Ash.Query.select([:target_id])

    named =
      Intake
      |> Ash.Query.filter(
        build_number > 0 and
          fragment(
            "EXISTS (SELECT 1 FROM unnest(?) AS f WHERE f->>'pipeline_id' = ANY(?))",
            flows,
            ^ids
          )
      )
      |> Ash.Query.select([:flows])

    with {:ok, links} <- Ash.read(linked, tenant: tenant_id, authorize?: false),
         {:ok, requests} <- Ash.read(named, tenant: tenant_id, authorize?: false) do
      on_flows = for request <- requests, flow <- request.flows, do: flow["pipeline_id"]
      Enum.map(links, &to_string(&1.target_id)) ++ on_flows
    else
      {:error, error} ->
        Logger.error(
          "Intakes: the requests that built #{inspect(ids)} were not read: #{inspect(error)}"
        )

        []
    end
  end

  # One request per pipeline, the first by title when several hold a draft.
  defp drafts(tenant_id, actor, ids) do
    case Drafts.in_open_requests(actor, tenant_id) do
      {:ok, entries} ->
        for %{pipeline: %{id: id}, request: request} <- Enum.reverse(entries),
            id in ids,
            into: %{},
            do: {id, Map.take(request, [:id, :title])}

      # Logged there.
      {:error, _error} ->
        %{}
    end
  end
end
