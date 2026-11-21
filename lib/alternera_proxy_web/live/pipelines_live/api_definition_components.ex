defmodule AlterneraProxyWeb.PipelinesLive.ApiDefinitionComponents do
  @moduledoc """
  The parts of an API definition's operations that more than one screen
  draws: the editor's Drift and Examples sub-tabs
  (`Workbench.ApiDefinitionItem`), its Fix drifts wizard
  (`Workbench.ApiDefinitionFixWizard`) and the APIs tab's read view of an
  opened row (`PipelinesLive.ApiDefinitionsTab`).

    * `method_pill/1`: an operation's method, coloured by `method_colour/1`;
    * `kind_pill/1`: how a pipeline answers it (`Links.link/5`'s kind:
      one-to-one, covered, not implemented);
    * `drift_pill/1`: whether its facts agree (`drift_label/1`: "In step",
      "Drift · 2 facts", "Drift" when no pipeline answers);
    * `examples_pill/1`: how many examples it has;
    * `fact_table/1`: drift facts (`Drift.fact()`), each with its status
      (`status_label/1`), the definition's value and the pipeline's
      (`fact_value/1`, `fact_note/1`);
    * `example_fit/1`: what `ApiExamples.Listing` found in an example, in
      words: Out of date (a detached example), Invalid with a count, Valid, and what Try leaves to fill in.

  The colours are safe for red-green colour blindness, as
  `ObservatoryLive.StatusColours`: sky where the two sides agree, orange
  where they do not, and every pill says its outcome in words.
  """
  use AlterneraProxyWeb, :html

  require Logger

  alias AlterneraProxy.Pipelines.YamlSource

  @log "[PipelinesLive.ApiDefinitionComponents]"

  ## Words and colours

  @doc "The words for how a pipeline answers an operation."
  def kind_label(:one_to_one), do: "One-to-one"
  def kind_label(:covered), do: "Covered"
  def kind_label(:not_implemented), do: "Not implemented"

  @doc "The pill colour of a link kind: sky where the two agree, orange where they do not."
  def kind_colour(:one_to_one), do: "sky"
  def kind_colour(:covered), do: "yellow"
  def kind_colour(:not_implemented), do: "orange"

  @doc "A link kind's tooltip."
  def kind_title(:one_to_one), do: "A pipeline matches this operation and nothing else"

  def kind_title(:covered),
    do: "The pipeline that answers it matches more than this operation"

  def kind_title(:not_implemented), do: "No pipeline answers this operation"

  @doc "The words for a fact's status."
  def status_label(:same), do: "Same"
  def status_label(:differs), do: "Differs"
  def status_label(:definition_only), do: "Only in the definition"
  def status_label(:pipeline_only), do: "Only in the pipeline"

  @doc """
  The pill colour of a fact's status: sky for agreement, orange for any
  drift (a missing side is drift too); the label says which kind.
  """
  def status_colour(:same), do: "sky"
  def status_colour(_drift), do: "orange"

  @doc "The pill colour of an HTTP method."
  def method_colour("GET"), do: "sky"
  def method_colour("POST"), do: "emerald"
  def method_colour("PUT"), do: "indigo"
  def method_colour("PATCH"), do: "indigo"
  def method_colour("DELETE"), do: "fuchsia"
  def method_colour(_method), do: "gray"

  @doc "The facts of a drift report's row that do not agree."
  def differing_facts(row), do: Enum.filter(row.facts, &(&1.status != :same))

  @doc "A drift report row's drift in words."
  def drift_label(%{drift?: false}), do: "In step"
  def drift_label(%{link: %{kind: :not_implemented}}), do: "Drift"

  def drift_label(row) do
    case length(differing_facts(row)) do
      1 -> "Drift · 1 fact"
      differ -> "Drift · #{differ} facts"
    end
  end

  @doc "The pill colour of a drift report's row: orange when it drifts, sky when in step."
  def drift_colour(%{drift?: true}), do: "orange"
  def drift_colour(_row), do: "sky"

  ## Pills

  attr :method, :string, required: true

  @doc "An operation's method as a pill of a fixed width, so that paths line up."
  def method_pill(assigns) do
    ~H"""
    <.alternera_badge color={method_colour(@method)} class="font-mono w-16 justify-center shrink-0">
      {@method}
    </.alternera_badge>
    """
  end

  attr :id, :string, required: true
  attr :kind, :atom, required: true

  @doc "How a pipeline answers an operation."
  def kind_pill(assigns) do
    ~H"""
    <.alternera_badge id={@id} color={kind_colour(@kind)} title={kind_title(@kind)} class="shrink-0">
      {kind_label(@kind)}
    </.alternera_badge>
    """
  end

  attr :id, :string, required: true
  attr :row, :map, required: true, doc: "a `Drift.report/2` operation row"

  @doc "Whether an operation's facts agree with its pipeline."
  def drift_pill(assigns) do
    ~H"""
    <.alternera_badge id={@id} color={drift_colour(@row)} class="shrink-0">
      {drift_label(@row)}
    </.alternera_badge>
    """
  end

  attr :id, :string, required: true
  attr :count, :integer, required: true
  attr :title, :string, default: nil

  @doc "How many examples an operation has."
  def examples_pill(assigns) do
    ~H"""
    <.alternera_badge id={@id} color="gray" title={@title} class="shrink-0">
      {@count} {if(@count == 1, do: "example", else: "examples")}
    </.alternera_badge>
    """
  end

  ## Facts

  attr :id, :string, required: true
  attr :facts, :list, required: true, doc: "`Drift.fact()`s"

  @doc "Drift facts as a table: the fact, its status, and each side's value."
  def fact_table(assigns) do
    ~H"""
    <table id={@id} class="alternera-table alternera-table-compact text-xs">
      <thead>
        <tr>
          <th class="w-32">Fact</th>
          <th class="w-28">Status</th>
          <th>Definition</th>
          <th>Pipeline</th>
        </tr>
      </thead>
      <tbody>
        <tr :for={fact <- @facts} data-fact={fact.fact}>
          <td class="whitespace-nowrap align-top">{fact.label}</td>
          <td class="align-top">
            <.alternera_badge color={status_colour(fact.status)} class="whitespace-nowrap">
              {status_label(fact.status)}
            </.alternera_badge>
          </td>
          <%= if fact.status == :same do %>
            <td colspan="2" class="align-top">
              <.fact_value value={fact.definition} />
              <.fact_note note={fact.note} />
            </td>
          <% else %>
            <td class="align-top"><.fact_value value={fact.definition} /></td>
            <td class="align-top">
              <.fact_value value={fact.pipeline} />
              <.fact_note note={fact.note} />
            </td>
          <% end %>
        </tr>
      </tbody>
    </table>
    """
  end

  attr :note, :string, default: nil

  @doc """
  A fact's note, one paragraph per line: the Answers and Parameters facts
  write one line per finding.
  """
  def fact_note(assigns) do
    ~H"""
    <div :if={@note} class="mt-1 space-y-0.5 text-gray-500 dark:text-gray-300">
      <p :for={line <- String.split(@note, "\n")}>{line}</p>
    </div>
    """
  end

  attr :value, :any, required: true

  @doc "A fact's value: nothing, words, a list of words, or YAML."
  def fact_value(assigns) do
    # An empty list says nothing either: no path parameters.
    value = if assigns.value == [], do: nil, else: assigns.value
    assigns = assign(assigns, value: value, short: short_value(value))

    ~H"""
    <%= cond do %>
      <% is_nil(@value) -> %>
        <span class="text-gray-400 dark:text-gray-500">none</span>
      <% @short -> %>
        <%!-- Cut to one line; a click shows it whole (and cuts it again). --%>
        <div
          class="max-w-md font-mono break-all line-clamp-1 cursor-pointer"
          title="Click to show it whole"
          phx-click={JS.toggle_class("line-clamp-1")}
        >
          {@short}
        </div>
      <% true -> %>
        <pre class="max-h-40 overflow-auto font-mono text-[11px] whitespace-pre-wrap break-all">{yaml_value(@value)}</pre>
    <% end %>
    """
  end

  defp short_value(nil), do: nil
  defp short_value(value) when is_binary(value), do: value

  defp short_value(values) when is_list(values) do
    if Enum.all?(values, &is_binary/1), do: Enum.join(values, ", "), else: nil
  end

  defp short_value(_value), do: nil

  # A value that is neither words nor a list of words, as YAML: a map as
  # the document writes it, a list of anything else as a list.
  defp yaml_value(value) when is_map(value), do: YamlSource.write(value)

  defp yaml_value(values) when is_list(values) do
    case Ymlr.document(values) do
      {:ok, yaml} ->
        String.replace_prefix(yaml, "---\n", "")

      {:error, reason} ->
        Logger.error("#{@log} a fact's list not written as YAML: #{inspect(reason)}")
        inspect(values)
    end
  end

  defp yaml_value(value), do: to_string(value)

  ## Examples

  attr :row, :map, required: true, doc: "an `ApiExamples.Listing` row"

  @doc """
  Whether an example is valid against its operation's schemas, in words:
  Out of date (detached: the document no longer has part of it), Invalid with how many
  values their schemas refuse, or Valid; and how many parts Try leaves to
  fill in. Every pill's tooltip says what it means or which values.
  """
  def example_fit(assigns) do
    ~H"""
    <%= cond do %>
      <% @row.missing != [] -> %>
        <.alternera_badge color="orange" title={Enum.join(@row.missing, "; ")}>
          Out of date
        </.alternera_badge>
      <% @row.misfits != [] -> %>
        <.alternera_badge
          color="orange"
          title={Enum.map_join(@row.misfits, "; ", &"#{&1.at}: #{&1.message}")}
        >
          Invalid · {length(@row.misfits)} {if(length(@row.misfits) == 1,
            do: "value",
            else: "values"
          )}
        </.alternera_badge>
      <% true -> %>
        <.alternera_badge color="sky" title="Every value passes its operation's schemas">
          Valid
        </.alternera_badge>
    <% end %>
    <.alternera_badge
      :if={@row.gaps != []}
      color="gray"
      title={"Try leaves to fill in: " <> Enum.join(@row.gaps, "; ")}
    >
      {length(@row.gaps)} to fill in
    </.alternera_badge>
    """
  end
end
