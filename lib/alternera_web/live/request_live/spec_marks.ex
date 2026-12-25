defmodule AlterneraWeb.RequestLive.SpecMarks do
  @moduledoc """
  A request that changes a spec, as its page says it: which spec, which
  of its systems, flows and data rows are its changes on top of that spec
  (`Alternera.Intakes.SpecChange`), and, once it is built, what landed in
  the spec.

  `read/1` gives what the page keeps (`%{spec:, changes:}`); `marks/2` a
  part's rows as `%{id => :added | :changed}` for the badges; `summary/1`
  the one line at the top of Landscape; `removed/1` the rows the request
  takes out of the spec; `landed/2` the sentences after a build: what it
  wrote into the spec's landscape and into its scenarios.
  """

  use Phoenix.Component

  import AlterneraWeb.AlterneraCoreComponents, only: [alternera_badge: 1]

  require Logger

  alias Alternera.Intakes.SpecChange

  @parts [systems: "system", flows: "flow", data_rows: "data row"]
  @none %{spec: nil, changes: nil}

  @type t :: %{spec: %{id: String.t(), name: String.t()} | nil, changes: map() | nil}

  @doc "The spec a request names and what the request changes in it; both nil without a spec."
  @spec read(struct()) :: t()
  def read(request) do
    with %{} = spec <- SpecChange.spec(request),
         {:ok, changes} <- SpecChange.landscape_changes(request) do
      %{spec: spec, changes: changes}
    else
      nil ->
        @none

      {:error, error} ->
        Logger.error(
          "Requests: failed to read what #{request.id} changes in its spec: #{inspect(error)}"
        )

        %{spec: SpecChange.spec(request), changes: nil}
    end
  end

  @doc "The rows of `part` this request adds or changes: `%{id => :added | :changed}`."
  @spec marks(t(), :systems | :flows | :data_rows) :: %{String.t() => :added | :changed}
  def marks(%{changes: %{} = changes}, part),
    do:
      for(
        %{id: id, change: change} <- changes[part],
        change != :removed,
        into: %{},
        do: {id, change}
      )

  def marks(_none, _part), do: %{}

  @doc "The rows this request takes out of the spec, as `{word, name}`."
  @spec removed(t()) :: [{String.t(), String.t()}]
  def removed(%{changes: %{} = changes}),
    do:
      for(
        {part, word} <- @parts,
        %{change: :removed, name: name} <- changes[part],
        do: {word, name}
      )

  def removed(_none), do: []

  @doc "What the spec keeps against the request, a sentence each."
  @spec kept(t()) :: [String.t()]
  def kept(%{changes: %{kept: kept}}), do: kept
  def kept(_none), do: []

  @doc "The one line on Landscape: what the request changes in its spec, or that it changes nothing."
  @spec summary(t()) :: String.t() | nil
  def summary(%{spec: nil}), do: nil
  def summary(%{spec: spec, changes: nil}), do: "This request changes the spec #{spec.name}."

  def summary(%{spec: spec, changes: changes}) do
    counts =
      for {part, word} <- @parts,
          {change, verb} <- [added: "added", changed: "changed", removed: "removed"],
          n = Enum.count(changes[part], &(&1.change == change)),
          n > 0,
          do: "#{count(n, word)} #{verb}"

    case counts do
      [] -> "In step with the spec #{spec.name}."
      counts -> "This request changes the spec #{spec.name}: #{Enum.join(counts, ", ")}."
    end
  end

  @doc """
  What building the request wrote into its spec (the transition's
  `spec_change` metadata), as a sentence; nil when it wrote nothing there.
  """
  @spec landed(struct(), String.t() | nil) :: String.t() | nil
  def landed(built, spec_name) do
    case built.__metadata__[:spec_change] do
      %{added: added, changed: changed, removed: removed} = change ->
        counts =
          for {rows, verb} <- [{added, "added"}, {changed, "changed"}, {removed, "removed"}],
              rows != [],
              do: "#{length(rows)} #{verb}"

        named = if spec_name, do: "the spec #{spec_name}", else: "the spec"

        scenarios = scenarios_landed(change[:scenarios])

        lead =
          cond do
            counts != [] -> "Built. In #{named}: #{Enum.join(counts, ", ")}."
            scenarios == [] -> "Built. Nothing changed in #{named}."
            true -> "Built. The landscape of #{named} is as it was."
          end

        Enum.join(
          [lead] ++ scenarios ++ Map.get(change, :kept, []),
          " "
        )

      _none ->
        nil
    end
  end

  # The scenarios a build wrote (`Alternera.Specs.ScenarioChange`): how
  # many it added, reworded and removed, the features it added, and a
  # sentence for each row that went another way than it said.
  defp scenarios_landed(%{} = scenarios) do
    counts =
      for {key, verb} <- [added: "added", reworded: "reworded", removed: "removed"],
          rows = Map.get(scenarios, key, []),
          rows != [],
          do: "#{length(rows)} #{verb}"

    features =
      case Map.get(scenarios, :features, []) do
        [] -> []
        [name] -> ["The feature #{name} is new."]
        names -> ["The features #{Enum.join(names, ", ")} are new."]
      end

    if(counts == [], do: [], else: ["Its scenarios: #{Enum.join(counts, ", ")}."]) ++
      features ++ Map.get(scenarios, :kept, [])
  end

  defp scenarios_landed(_none), do: []

  @doc "The badge on a row this request adds to its spec or changes there, in words."
  attr :change, :atom, default: nil
  attr :id, :string, default: nil

  def change_badge(assigns) do
    ~H"""
    <.alternera_badge
      :if={@change == :added}
      id={@id}
      color="blue"
      title="This request adds it to the spec"
    >
      New in the spec
    </.alternera_badge>
    <.alternera_badge
      :if={@change == :changed}
      id={@id}
      color="purple"
      title="This request changes it in the spec"
    >
      Changed in the spec
    </.alternera_badge>
    """
  end

  defp count(1, word), do: "1 #{word}"
  defp count(n, word), do: "#{n} #{word}s"
end
