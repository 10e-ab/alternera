defmodule Alternera.Testing.MigrationState do
  @moduledoc """
  How far a migration (`Pipelines.MigrationUnit`) has come, in facts and in the
  sentences that say it: who answers in each environment it is in, how the last
  comparison there counts, what keeps the pipeline from being switched to, and
  what is next. The screens (`AlterneraWeb.MigrationsLive`) and the MCP tools
  (`Mcp.MigrationTools`) both read it, so a person and the assistant are told the
  same.
  """

  require Ash.Query
  require Logger

  alias Alternera.ErrorMessage
  alias Alternera.Pipelines.Engine
  alias Alternera.Pipelines.MigrationSite
  alias Alternera.Pipelines.MigrationSwitch
  alias Alternera.Pipelines.MigrationUnit
  alias Alternera.Pipelines.Releases
  alias Alternera.RecordRef
  alias Alternera.Testing.FlowBatch
  alias Alternera.Testing.FlowComparison
  alias Alternera.Testing.MigrationComparison
  alias Ash.Error.Changes.InvalidAttribute

  @most 2_000

  @typedoc """
  A migration as it is shown: `places`, one for each environment it is in, Live
  last, and how many differences are `open`. A place where the old platform
  answers has in `blocked` what keeps the pipeline from it
  (`MigrationSwitch.blocked/3`), or nil.
  """
  @type row :: %{
          unit: MigrationUnit.t(),
          findings: [map()],
          open: non_neg_integer(),
          places: [map()]
        }

  @doc """
  The migrations of `query`, by name, as rows: `{:ok, rows}` or
  `{:error, reason}` (logged).
  """
  @spec read(Ash.Query.t() | module(), keyword()) :: {:ok, [row()]} | {:error, term()}
  def read(query, opts) do
    with {:ok, units} <-
           query
           |> Ash.Query.sort(:name)
           |> Ash.Query.load([
             :pipeline,
             :spec,
             request: [:spec],
             sites: [reverse_site: [:hostnames]]
           ])
           |> Ash.read(opts),
         {:ok, environments} <- environments(opts[:tenant]) do
      sets = sets(units, environments, opts[:tenant])
      runs = runs(units, opts[:tenant])

      Enum.reduce_while(units, {:ok, []}, fn unit, {:ok, rows} ->
        case MigrationComparison.findings(unit, opts[:actor]) do
          {:ok, findings} ->
            {:cont, {:ok, [row(unit, findings, {environments, sets, runs}) | rows]}}

          {:error, error} ->
            {:halt, {:error, error}}
        end
      end)
      |> then(&with {:ok, rows} <- &1, do: {:ok, Enum.reverse(rows)})
    else
      {:error, error} ->
        Logger.error("Migrations of #{opts[:tenant]} were not read: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc """
  The row of the migration `value` names (id or name), read with `read/2`'s `opts`,
  or the sentence that says why there is none.
  """
  @spec find(String.t(), keyword()) :: {:ok, row()} | {:error, String.t()}
  def find(value, opts) do
    with {:ok, units} <- MigrationUnit |> Ash.Query.select([:id, :name]) |> Ash.read(opts),
         {:ok, %{id: id}} <- RecordRef.pick(units, value, "migration"),
         {:ok, [row]} <- read(Ash.Query.filter(MigrationUnit, id == ^id), opts) do
      {:ok, row}
    else
      {:error, {_reason, message}} when is_binary(message) ->
        {:error, message}

      {:ok, []} ->
        {:error, "The migration is gone"}

      {:error, error} ->
        Logger.error("Migrations of #{opts[:tenant]} were not read: #{inspect(error)}")
        {:error, "The migrations could not be read"}
    end
  end

  @doc """
  The places of `row` that `environment` names, all of them for none: by the
  environment's name, `live` for the default one, or the site's host, which tells
  two sites in the same environment apart.
  """
  @spec places(row(), String.t() | nil) :: {:ok, [map()]} | {:error, String.t()}
  def places(row, blank) when blank in [nil, ""], do: {:ok, row.places}

  def places(row, environment) do
    wanted = environment |> String.trim() |> String.downcase()
    names = &[String.downcase(&1.name), &1.key, String.downcase(&1.host || "")]

    case Enum.filter(row.places, &(wanted in names.(&1))) do
      [place] ->
        {:ok, [place]}

      [] ->
        names = Enum.map_join(row.places, ", ", & &1.name)
        {:error, "#{row.unit.name} is not in #{inspect(environment)}: it is in #{names}"}

      several ->
        {:error,
         "#{row.unit.name} has several sites in #{inspect(environment)}, name one by its host: " <>
           Enum.map_join(several, ", ", & &1.host)}
    end
  end

  defp environments(tenant_id) do
    with :error <- MigrationSite.environments(tenant_id), do: {:error, :environments_not_read}
  end

  # The pipelines that run in each environment where one of `units` answers, as
  # ids, by its id (nil: Live). One that could not be read (logged) is not there.
  defp sets(units, environments, tenant_id) do
    for %{sites: sites} <- units,
        %{answers: :new, reverse_site: reverse_site} <- sites,
        uniq: true do
      environment = MigrationSite.environment(reverse_site, environments)
      environment && environment.id
    end
    |> Enum.reduce(%{}, fn id, sets ->
      set =
        with :default <- Engine.served_set(tenant_id, id), do: Releases.live_pipelines(tenant_id)

      case set do
        {:ok, pipelines} -> Map.put(sets, id, MapSet.new(pipelines, &to_string(&1.id)))
        :error -> sets
      end
    end)
  end

  # What the environments run, read once and only when a switch is ahead.
  defp runs(units, tenant_id) do
    ahead? =
      Enum.any?(units, fn %{pipeline: pipeline, sites: sites} ->
        match?(%{enabled: true}, pipeline) and Enum.any?(sites, &(&1.answers == :old))
      end)

    if ahead?, do: MigrationSwitch.runs(to_string(tenant_id)), else: :error
  end

  defp row(unit, findings, read) do
    places =
      unit.sites
      |> Enum.map(&place(&1, unit, findings, read))
      |> Enum.sort_by(&{&1.key == "live", String.downcase(&1.name)})

    %{
      unit: unit,
      findings: findings,
      open: Enum.count(findings, &(&1.status == :open)),
      places: places
    }
  end

  defp place(site, unit, findings, {environments, sets, runs}) do
    named = MigrationSite.environment(site.reverse_site, environments)
    set = sets[named && named.id]

    environment =
      named ||
        %{id: "live", name: "Live (default)", color: "#0D9488"}

    %{
      site: site,
      key: environment.id,
      name: environment.name,
      color: environment.color || "#6B7280",
      host: host(site.reverse_site),
      compared: length(site.compared_ids),
      stopped?: site.answers == :new and set != nil and to_string(unit.pipeline_id) not in set,
      blocked:
        if(site.answers == :old,
          do: MigrationSwitch.blocked(unit.pipeline, site.reverse_site, runs)
        ),
      counts: MigrationComparison.counts(site, findings)
    }
  end

  defp host(%{hostnames: [host]}), do: host
  defp host(%{hostnames: [host | more]}), do: "#{host} and #{length(more)} more"
  defp host(%{name: name}), do: name

  @doc """
  The places a difference comes from, with its own requests there: `ids`, the
  newest first, and `current?`, whether the last comparison of the place found
  it. A difference that none of them had is from none.
  """
  @spec seen_in(map(), [map()]) :: [%{place: map(), ids: [String.t()], current?: boolean()}]
  def seen_in(finding, places) do
    for place <- places,
        here = MapSet.new(place.site.compared_ids),
        ids = Enum.filter(finding.exchange_ids, &(&1 in here)),
        ids != [],
        do: %{place: place, ids: ids, current?: MigrationComparison.current?(finding, place.site)}
  end

  @doc "The environments `rows` are in, `{key, name}`, Live last."
  @spec columns([row()]) :: [{String.t(), String.t()}]
  def columns(rows) do
    rows
    |> Enum.flat_map(& &1.places)
    |> Enum.uniq_by(& &1.key)
    |> Enum.sort_by(&{&1.key == "live", String.downcase(&1.name)})
    |> Enum.map(&{&1.key, &1.name})
  end

  @doc "How the last comparison of a place came out, in words."
  @spec compared_words(map()) :: String.t()
  def compared_words(%{site: %{compared_at: nil}}), do: "Not compared"
  def compared_words(%{compared: 0}), do: "No requests to compare"

  def compared_words(%{compared: total, counts: %{different: different}}) when different > 0,
    do: "#{number(different)} of #{number(total)} differ"

  def compared_words(%{compared: total, counts: %{failing: failing}}) when failing > 0,
    do: "#{number(failing)} of #{number(total)} fail, all reviewed"

  def compared_words(%{compared: total, counts: %{not_compared: left}}) when left > 0,
    do: "#{number(left)} of #{number(total)} not compared"

  def compared_words(%{compared: total, counts: %{decided: decided}}) when decided > 0,
    do: "#{number(decided)} of #{number(total)} differ, all reviewed"

  def compared_words(%{compared: total}), do: "All #{number(total)} the same"

  @doc "Whether the last comparison of a place had requests and could compare none of them."
  @spec none_compared?(map()) :: boolean()
  def none_compared?(%{compared: total, counts: %{not_compared: left}}),
    do: total > 0 and left == total

  @doc """
  What to know of a comparison before the switch, as sentences: that nothing was
  compared, or on how many requests the pipeline fails and how many were left out.
  """
  @spec before_switch(map()) :: [String.t()]
  def before_switch(%{site: %{compared_at: nil}, name: name}),
    do: ["Nothing was compared in #{name}."]

  def before_switch(%{compared: 0, name: name}), do: ["Nothing was compared in #{name}."]

  def before_switch(%{compared: total, counts: counts}) do
    of = "of #{requests(total)}"

    [
      counts.failing > 0 && "The new pipeline fails on #{number(counts.failing)} #{of}.",
      counts.not_compared > 0 && "#{number(counts.not_compared)} #{of} could not be compared."
    ]
    |> Enum.filter(& &1)
  end

  @typedoc "How `next_words/1`'s words are meant: something to do, something wrong, or good."
  @type tone :: :neutral | :attention | :good

  @doc "What is next for a migration, in a few words."
  @spec next_words(row()) :: {String.t(), tone()}
  def next_words(%{unit: %{pipeline_id: nil}}), do: {"Needs a pipeline", :neutral}

  def next_words(%{unit: unit, places: places, open: open}) do
    case stopped(places) || left(places) do
      nil ->
        {"Done", :good}

      %{stopped?: true, name: name} ->
        {"Does not run in #{name}", :attention}

      %{site: %{answers: :new, compare: true}} when open > 0 ->
        {"#{number(open)} to review", :attention}

      %{site: %{answers: :new}, name: name} ->
        {"Mark #{name} as done", :good}

      old ->
        next_at_old(old, unit, open)
    end
  end

  defp next_at_old(%{name: name} = place, unit, open) do
    cond do
      none_compared?(place) -> {"Not compared in #{name}", :neutral}
      open > 0 -> {"#{number(open)} to review", :attention}
      place.counts.failing > 0 -> {"Fails in #{name}, reviewed", :attention}
      unit.compared_at == nil -> {"Can be compared", :neutral}
      place.compared == 0 -> {"Not compared in #{name}", :neutral}
      place.blocked != nil -> blocked_words(place)
      true -> {"Ready to switch #{name}", :good}
    end
  end

  defp blocked_words(%{blocked: {:off, _what}}), do: {"Pipeline is turned off", :neutral}

  defp blocked_words(%{blocked: {:not_released, _what}, name: name}),
    do: {"Not released in #{name}", :neutral}

  defp blocked_words(%{name: name}), do: {"Not known in #{name}", :neutral}

  @doc """
  The place with something left to do: the first where the old platform answers,
  else the first that is not marked as done, else nil.
  """
  @spec left([map()]) :: map() | nil
  def left(places) do
    Enum.find(places, &(&1.site.answers == :old)) || Enum.find(places, &(not &1.site.done))
  end

  @doc """
  The first place that was switched to the new pipeline and does not run it: it
  was turned off or deleted since, or a release without it was made live.
  """
  @spec stopped([map()]) :: map() | nil
  def stopped(places), do: Enum.find(places, & &1.stopped?)

  @doc "What to do next, as a sentence or two."
  @spec todo(row()) :: String.t()
  def todo(%{unit: %{pipeline_id: nil}}), do: "Add the new pipeline."

  def todo(%{places: places} = row) do
    case stopped(places) do
      nil -> next_step(row)
      %{name: name} -> "Turn the new pipeline on in #{name}, or release it there, or switch back."
    end
  end

  defp next_step(%{unit: unit, places: places, open: open}) do
    place = left(places)

    case place do
      nil ->
        "Nothing. This migration is done."

      %{site: %{answers: :new, compare: compare?}, name: name} when open == 0 or not compare? ->
        "Mark #{name} as done once you no longer need the old platform there."

      %{site: %{answers: :old}, compared: total, counts: %{not_compared: total}} when total > 0 ->
        "No request in #{place.name} could be compared, so nothing says yet " <>
          "whether the new pipeline is right."

      _place when open == 1 ->
        "Review the open difference."

      _place when open > 1 ->
        "Review the #{number(open)} open differences."

      %{name: name} when unit.compared_at == nil ->
        "Turn on Compare in #{name}."

      %{compared: 0} = place ->
        not_compared(place)

      place ->
        Enum.join([switch_words(place) | before_switch(place)], " ")
    end
  end

  defp switch_words(%{blocked: nil, name: name}), do: "Switch #{name} to the new pipeline."

  defp switch_words(%{blocked: {:unread, _what}, name: name}),
    do: "What #{name} runs could not be read, so it cannot be switched now."

  defp switch_words(%{blocked: {_why, what}, name: name}), do: "To switch #{name}, #{what}."

  defp not_compared(%{site: %{compare: true}, name: name}),
    do: "Compare again once requests have come in in #{name}. None is recorded yet."

  defp not_compared(%{name: name}), do: "Turn on Compare in #{name}."

  @doc "What a difference (`MigrationFinding`) is, in a few words."
  @spec title(map()) :: String.t()
  def title(%{where: "step", outcome: :failed, part: part}), do: "The step #{part} failed"
  def title(%{where: "step", part: part}), do: "The step #{part} was not run"
  def title(%{where: "copy"}), do: "The old platform could not be asked"
  def title(%{where: "recording"}), do: "The recording has no backend calls"
  def title(%{where: "answer", part: "Status", name: "" <> statuses}), do: "Status #{statuses}"
  def title(%{where: "order"}), do: "The calls come in another order"
  def title(%{part: "Call"}), do: "Only one side makes this call"
  def title(%{part: part, name: nil}), do: "#{part} differs"
  def title(%{part: part, name: name}), do: "#{part} #{name} differs"

  @doc "Where a difference shows, in words: the answer, the backend calls, or the call itself."
  @spec where(map()) :: String.t()
  def where(%{where: "answer"}), do: "Answer to the client"
  def where(%{where: "order"}), do: "Backend calls"
  def where(%{where: "copy", part: why}), do: why

  def where(%{where: "recording"}),
    do:
      "The new pipeline calls a backend, and no call of the old platform is recorded to answer it from. " <>
        "This says nothing about whether the pipeline is right."

  def where(%{where: "step"}), do: "New pipeline"
  def where(%{where: where}), do: where

  @refused_fields ~w(answers compare done pipeline_id site_ids)a

  @doc """
  What a write to a migration was refused for, as a sentence: the rules' own words
  without the name of the field, which says nothing to who reads it.
  """
  @spec refusal(term()) :: String.t()
  def refusal(%{errors: [_ | _] = errors} = error) do
    if Enum.all?(
         errors,
         &match?(%InvalidAttribute{field: field} when field in @refused_fields, &1)
       ),
       do: errors |> Enum.map_join(", ", &ErrorMessage.field_message/1) |> sentence(),
       else: ErrorMessage.human(error)
  end

  def refusal(error), do: ErrorMessage.human(error)

  @doc "Why `MigrationComparison.run/2` compared nothing, as a sentence."
  @spec compare_refusal(term()) :: String.t()
  def compare_refusal(:not_allowed), do: "You don't have permission to compare."
  def compare_refusal(:not_comparing), do: "Turn on Compare in an environment first."
  def compare_refusal(:no_pipeline), do: "The pipeline no longer exists."
  def compare_refusal(reason), do: FlowComparison.refusal(reason)

  @doc "`words` with a capital first and a full stop."
  @spec sentence(String.t()) :: String.t()
  def sentence(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest <> "."
  def sentence(""), do: ""

  @doc """
  How many recorded requests of the last 30 days came in at the reverse site and
  belong to the migration: `{count, more?}`, where `more?` says that older ones
  were not looked at, or `:error` (logged).
  """
  @spec recorded(String.t(), MigrationUnit.t(), term()) :: {non_neg_integer(), boolean()} | :error
  def recorded(site_id, unit, actor) do
    case FlowBatch.requests_of_site(site_id, unit, actor: actor, limit: @most) do
      {:ok, %{ids: ids, more?: more?}} ->
        {length(ids), more? or length(ids) == @most}

      # Logged by the read.
      {:error, _error} ->
        :error
    end
  end

  @spec recorded_words({non_neg_integer(), boolean()} | :error | nil) :: String.t()
  def recorded_words(nil), do: "Counting the recorded requests…"
  def recorded_words(:error), do: "The recorded requests could not be counted"
  def recorded_words({0, _more?}), do: "No requests recorded yet"
  def recorded_words({1, false}), do: "1 request recorded"

  def recorded_words({count, more?}),
    do: "#{number(count)}#{if more?, do: "+"} requests recorded"

  @doc "`1 request`, `2 requests`."
  @spec requests(non_neg_integer()) :: String.t()
  def requests(1), do: "1 request"
  def requests(count), do: "#{number(count)} requests"

  @doc "A count with its thousands apart."
  @spec number(non_neg_integer()) :: String.t()
  def number(count),
    do: count |> to_string() |> String.replace(~r/\B(?=(\d{3})+$)/, ",")
end
