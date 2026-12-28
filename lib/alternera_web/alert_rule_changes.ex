defmodule AlterneraWeb.AlertRuleChanges do
  @moduledoc """
  The alert rules a request's draft changes (`Alerts.DraftRules`), as the
  screens show them: the draft's Alerts view and the pipeline's own
  (`AlertsHere`), the draft's History, the request's page and Releases say a
  change in the same words.
  """

  use AlterneraWeb, :html

  alias Alternera.Alerts.DraftRules
  alias Alternera.Alerts.OwnRule
  alias AlterneraWeb.AlertRuleDraft

  @labels %{
    "name" => "name",
    "environment_id" => "environment",
    "scope" => "which calls",
    "system_id" => "which calls",
    "ref" => "which calls",
    "ref_name" => "which calls",
    "made_by" => "which calls",
    "conditions" => "conditions",
    "compare" => "more or fewer",
    "amount" => "how many",
    "unit" => "calls or percent",
    "answer" => "which answers",
    "status" => "status",
    "slower_ms" => "how slow",
    "window" => "minutes counted",
    "over_after" => "when it is over",
    "text" => "text",
    "enabled" => "on or off",
    "tell" => "who is told",
    "urgency" => "urgency",
    "quiet_from" => "quiet hours",
    "quiet_to" => "quiet hours"
  }

  @doc "The fields of a rule in words, each once."
  @spec field_words([String.t()]) :: [String.t()]
  def field_words(fields), do: fields |> Enum.map(&Map.get(@labels, &1, &1)) |> Enum.uniq()

  @doc "How many alert rules, in words."
  @spec count(non_neg_integer()) :: String.t()
  def count(1), do: "1 alert rule"
  def count(n), do: "#{n} alert rules"

  @doc "What going live asks of who does it, for a question that names the rules; nil for none."
  @spec goes_live([map()], boolean()) :: String.t() | nil
  def goes_live([], _release_control), do: nil

  def goes_live(rules, release_control) do
    names = Enum.map_join(rules, ", ", & &1.name)

    # A draft that changes no step takes no new version, so a rule may wait
    # for one that is live already.
    how =
      if release_control,
        do:
          "They go live with the release, and right now where this version runs already " <>
            "or the environment follows saves.",
        else: "They go live with the pipeline."

    "It also changes #{count(length(rules))} (#{names}). #{how} " <>
      "Only a tenant admin can make them live."
  end

  @doc "A refusal's text (`{:goes_live, text}`) as a sentence of its own."
  @spec sentence(String.t()) :: String.t()
  def sentence(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest <> "."

  attr :kind, :atom, required: true
  attr :rest, :global

  @doc "What a draft does with a rule: New, Changed or Removed."
  def badge(assigns) do
    ~H"""
    <.alternera_badge color={colour(@kind)} {@rest}>{kind_word(@kind)}</.alternera_badge>
    """
  end

  # As a step's marks in History (`FlowHistoryPanel.diff_badge/1`).
  defp colour(:add), do: "sky"
  defp colour(:change), do: "amber"
  defp colour(:remove), do: "orange"

  defp kind_word(:add), do: "new"
  defp kind_word(:change), do: "changed"
  defp kind_word(:remove), do: "removed"

  attr :id, :string, required: true
  attr :entry, :map, required: true, doc: "`DraftRules`' entry, with a change"
  attr :can_change, :boolean, required: true
  attr :target, :any, required: true

  attr :undo, :string,
    default: "Undo",
    doc: "what the button that takes the change back says"

  slot :inner_block, doc: "more buttons, before Undo"

  @doc """
  A changed rule's lines: what changed, and what somebody else changed in the
  same place meanwhile with the two ways to settle it. Undo and the choices go
  to `target` as `undo_rule` and `resolve_rule`.
  """
  def change(assigns) do
    assigns = assign(assigns, :clash, clash(assigns.entry))

    ~H"""
    <p :if={text = changed_words(@entry)} id={"#{@id}-what"}>{text}</p>
    <div :if={@clash} id={"#{@id}-clash"} class="mt-2" phx-click={%JS{}}>
      <.callout kind={:warning} size={:sm}>
        <:title>{@clash.title}</:title>
        <p>{@clash.text}</p>
        <div :if={@can_change} class="mt-2 flex flex-wrap gap-2">
          <.alternera_button
            :for={{pick, label} <- @clash.picks}
            id={"#{@id}-pick-#{pick}"}
            variant="secondary"
            size="xs"
            phx-click="resolve_rule"
            phx-value-change={@entry.row.id}
            phx-value-pick={pick}
            phx-target={@target}
          >
            {label}
          </.alternera_button>
        </div>
      </.callout>
    </div>
    <div :if={@can_change} class="alternera-here-foot">
      {render_slot(@inner_block)}
      <.alternera_button
        id={"#{@id}-undo"}
        variant="secondary"
        size="xs"
        phx-click="undo_rule"
        phx-value-change={@entry.row.id}
        phx-target={@target}
      >
        {@undo}
      </.alternera_button>
    </div>
    """
  end

  defp changed_words(%{row: %{kind: :change, fields: fields}}),
    do: "Changed: " <> Enum.join(field_words(fields |> Map.keys() |> Enum.sort()), ", ") <> "."

  defp changed_words(_entry), do: nil

  defp clash(%{conflicts: []}), do: nil

  defp clash(%{conflicts: :gone}) do
    %{
      title: "Somebody removed this rule",
      text: "The rule this changes is not there any more, so there is nothing to change.",
      picks: [{"theirs", "Drop the change"}]
    }
  end

  defp clash(%{conflicts: :moved}) do
    %{
      title: "Somebody moved this rule to other calls",
      text: "It is not about this pipeline any more, so it is changed under Rules.",
      picks: [{"theirs", "Drop the change"}]
    }
  end

  defp clash(%{conflicts: fields, row: %{kind: :remove}}) do
    %{
      title: "Somebody changed this rule",
      text: "Changed in the live rule since it was removed here: " <> words(fields) <> ".",
      picks: [{"mine", "Remove it anyway"}, {"theirs", "Keep the rule"}]
    }
  end

  defp clash(%{conflicts: fields, row: row, was: was}) do
    live = DraftRules.plain(was)

    %{
      title: "Changed in both places",
      text:
        fields
        |> Enum.map(
          &{Map.get(@labels, &1, &1), value(Map.get(row.fields, &1, row.base[&1])),
           value(live[&1])}
        )
        |> Enum.uniq_by(&elem(&1, 0))
        |> Enum.map_join(" ", fn {label, mine, theirs} ->
          "#{String.capitalize(label)}: #{mine} here, #{theirs} in the live rule."
        end),
      picks: [{"mine", "Use what is here"}, {"theirs", "Use the live rule's"}]
    }
  end

  defp words(fields), do: fields |> field_words() |> Enum.join(", ")

  defp value(nil), do: "nothing"
  defp value(true), do: "on"
  defp value(false), do: "off"
  defp value(value) when is_binary(value) or is_number(value), do: to_string(value)
  defp value(_map_or_list), do: "one set"

  @doc """
  What a change of `rule`'s form sets: the attributes of `attrs` that differ
  from those the form opened with. What the calls go to or come from is given
  whole when any of it differs, since its parts only mean something together.
  """
  @spec changed_attrs(OwnRule.t(), map(), map()) :: map()
  def changed_attrs(rule, attrs, names) do
    opened = rule |> AlertRuleDraft.of() |> AlertRuleDraft.attrs(names)
    changed = Map.reject(attrs, fn {field, value} -> opened[field] == value end)
    place = ~w(scope system_id ref made_by)a

    if Enum.any?(place, &Map.has_key?(changed, &1)),
      do: Map.merge(changed, Map.take(attrs, [:ref_name | place])),
      else: Map.delete(changed, :ref_name)
  end
end
