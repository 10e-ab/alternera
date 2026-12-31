defmodule Alternera.Assistant.MigrationCard do
  @moduledoc """
  What the permission card of a call that changes a migration shows
  (`Assistant.ConversationServer`): `switch_migration` with who answers what from
  then on, `decide_migration_differences` with each difference in words, a
  failure said to be one, and `compare_migration` and `update_migration` with the
  migration's name. The calls name ids, which say nothing to who is asked.
  """

  alias Alternera.Assistant.PermissionCard
  alias Alternera.Pipelines.MigrationSite
  alias Alternera.SystemActor
  alias Alternera.Testing.MigrationState

  @doc """
  `{title, target, change}` for a card over `args`, the arguments of `tool`, in
  `tenant_id`; nil for a call that names no migration, difference or
  environment there is (the tool refuses it).
  """
  @spec details(String.t(), String.t(), map()) ::
          {String.t(), String.t() | nil, map() | nil} | nil
  def details(tenant_id, tool, %{"migration" => migration} = args) when is_binary(migration) do
    case MigrationState.find(migration, tenant: tenant_id, actor: SystemActor.new()) do
      {:ok, row} -> card(tool, row, args)
      # Logged where it is an error; an unknown name is the tool's to refuse.
      {:error, _message} -> nil
    end
  end

  def details(_tenant_id, _tool, _args), do: nil

  @doc """
  Why a call of `tool` cannot do what it says, so that nobody is asked to allow
  it: a switch to a new pipeline that cannot answer there yet. nil for any other.
  """
  @spec refusal(String.t(), String.t(), map()) :: String.t() | nil
  def refusal(
        tenant_id,
        "switch_migration",
        %{"migration" => "" <> _ = migration, "environment" => "" <> _ = environment} = args
      ) do
    with "new_pipeline" <- args["to"],
         {:ok, row} <- MigrationState.find(migration, tenant: tenant_id, actor: SystemActor.new()),
         {:ok, [%{blocked: {_why, what}} = place]} <- MigrationState.places(row, environment) do
      "Nothing was switched, and the user was not asked. To switch #{place.name}, #{what}."
    else
      # An unknown name is the tool's to refuse.
      _switchable -> nil
    end
  end

  def refusal(_tenant_id, _tool, _args), do: nil

  defp card("switch_migration", row, %{"environment" => "" <> _ = environment, "to" => to}) do
    with {:ok, [place]} <- MigrationState.places(row, environment),
         {title, target, lines} <- switch(to, row, place) do
      {PermissionCard.visible(title), PermissionCard.visible(target), lines(lines)}
    else
      _none -> nil
    end
  end

  defp card("decide_migration_differences", row, %{"decisions" => [_ | _] = decisions}) do
    known = Map.new(row.findings, &{&1.id, &1})
    said = Enum.map(decisions, &decision(&1, known))

    if Enum.all?(said, &is_binary/1) do
      count = length(said)

      failures =
        Enum.count(
          decisions,
          &(known[&1["difference"]].outcome == :failed and &1["decision"] != "open")
        )

      failing =
        cond do
          failures == 0 -> nil
          count == 1 -> "clients get the failing answer"
          true -> "clients get the failing answer in #{failures} of them"
        end

      {PermissionCard.visible(
         "Decide #{count} #{if count == 1, do: "difference", else: "differences"} of #{row.unit.name}"
       ), failing, lines(said)}
    end
  end

  defp card("compare_migration", row, args) do
    case MigrationState.places(row, args["environment"]) do
      {:ok, places} ->
        names = Enum.map_join(places, ", ", & &1.name)

        copied =
          for %{site: %{answers: :new}} = place <- places,
              copies?(row.unit, place.site),
              do: place.host

        {PermissionCard.visible("Compare #{row.unit.name}"),
         PermissionCard.visible("in #{names}"),
         lines([
           copied != [] &&
             "Sends copies of requests that only read to the old platform, from #{Enum.join(copied, ", ")}."
         ])}

      {:error, _message} ->
        nil
    end
  end

  defp card("update_migration", row, args) do
    {target, change} = args |> Map.delete("migration") |> PermissionCard.arguments()
    {PermissionCard.visible("Change #{row.unit.name}"), target, change}
  end

  defp card(_tool, _row, _args), do: nil

  defp switch("new_pipeline", %{unit: unit} = row, place) do
    pipeline = if unit.pipeline, do: unit.pipeline.name, else: "no pipeline yet"

    {"Switch #{unit.name} to the new pipeline in #{place.name}",
     "#{pipeline} answers clients at #{place.host} from the next request on",
     [place.blocked && "Not possible yet: #{elem(place.blocked, 1)}."] ++
       MigrationState.before_switch(place) ++
       [
         row.open > 0 && "Differences still open: #{MigrationState.number(row.open)}.",
         copies?(unit, place.site) &&
           "Compare stays on: each comparison then sends copies of requests that only read to the old platform."
       ]}
  end

  defp switch("old_platform", %{unit: unit}, place) do
    {"Switch #{unit.name} back to the old platform in #{place.name}",
     "the old platform answers clients at #{place.host} from the next request on",
     [place.site.done && "The mark as done is taken away."]}
  end

  defp switch("done", %{unit: unit}, place),
    do: {"Mark #{unit.name} as done in #{place.name}", "at #{place.host}", []}

  defp switch("not_done", %{unit: unit}, place),
    do: {"Take the mark as done off #{unit.name} in #{place.name}", "at #{place.host}", []}

  defp switch(_to, _row, _place), do: nil

  defp copies?(unit, site),
    do: site.compare and MigrationSite.asks?(unit, site.reverse_site) == :ok

  defp decision(%{"difference" => id, "decision" => to}, known) when is_binary(to) do
    with %{} = finding <- known[id] do
      failed = if finding.outcome == :failed, do: " (the new pipeline fails here)"
      "#{word(to)}: #{MigrationState.title(finding)}, #{MigrationState.where(finding)}#{failed}"
    end
  end

  defp decision(_decision, _known), do: nil

  defp word("accepted"), do: "Accept as the new way"
  defp word("ignored"), do: "Ignore"
  defp word("open"), do: "Open again"
  defp word(other), do: other

  defp lines(lines) do
    case Enum.filter(lines, &is_binary/1) do
      [] -> nil
      lines -> %{content: lines |> Enum.join("\n") |> PermissionCard.visible()}
    end
  end
end
