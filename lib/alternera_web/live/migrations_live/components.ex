defmodule AlterneraWeb.MigrationsLive.Components do
  @moduledoc """
  What the list of migrations (`MigrationsLive`), the page of one
  (`MigrationsLive.Show`) and the part of a spec's or a request's page that
  lists its own (`MigrationsLive.Section`) share: a migration's requests in words
  (`requests_words/1`), and what it says of each environment (`read/2`,
  `answers/1`, `next/1`).
  """

  use AlterneraWeb, :html

  require Logger

  alias Alternera.Pipelines.Engine
  alias Alternera.Pipelines.MigrationSite
  alias Alternera.Pipelines.MigrationUnit
  alias Alternera.Pipelines.Releases
  alias Alternera.TenantFeatures
  alias Alternera.Testing.FlowBatch
  alias Alternera.Testing.MigrationComparison
  alias AlterneraWeb.PipelinesLive.FlowGraph

  import AlterneraWeb.SystemsLive.Components, only: [href: 2]

  @most 2_000

  @doc "A migration's requests in words: `POST /orders*`, or the conditions one by one."
  @spec requests_words(MigrationUnit.t()) :: String.t()
  def requests_words(%{conditions: []}), do: "All requests"

  def requests_words(%{conditions: conditions}) do
    words = Enum.map(conditions, &plain/1)

    if Enum.all?(words, &(elem(&1, 1) != nil)),
      do: words |> Enum.sort() |> Enum.map_join(" ", &elem(&1, 1)),
      else: FlowGraph.conditions_text(conditions, 80)
  end

  # A method and a path that say all there is to say, the method first.
  defp plain(%{"negate" => negate}) when negate not in [nil, false, "false"], do: {2, nil}

  defp plain(%{"type" => "method", "value" => value}),
    do: {0, value |> List.wrap() |> Enum.join(",")}

  defp plain(%{"type" => "path"} = condition) do
    if condition["operator"] in [nil, "equals", "wildcard", "template"],
      do: {1, condition["pattern"] || condition["value"]},
      else: {1, nil}
  end

  defp plain(_condition), do: {2, nil}

  @doc "Whether the tenant sees migrations: they are pipelines', so both have to be on."
  @spec available?(String.t() | nil) :: boolean()
  def available?(nil), do: false

  def available?(tenant_id),
    do: TenantFeatures.on?(tenant_id, :migrations) and TenantFeatures.on?(tenant_id, :pipelines)

  @typedoc """
  A migration as the screens show it: `places`, one for each environment it is
  in, Live last, and how many differences are `open`.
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

      Enum.reduce_while(units, {:ok, []}, fn unit, {:ok, rows} ->
        case MigrationComparison.findings(unit, opts[:actor]) do
          {:ok, findings} -> {:cont, {:ok, [row(unit, findings, environments, sets) | rows]}}
          {:error, error} -> {:halt, {:error, error}}
        end
      end)
      |> then(&with {:ok, rows} <- &1, do: {:ok, Enum.reverse(rows)})
    else
      {:error, error} ->
        Logger.error("Migrations of #{opts[:tenant]} were not read: #{inspect(error)}")
        {:error, error}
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

  defp row(unit, findings, environments, sets) do
    places =
      unit.sites
      |> Enum.map(&place(&1, unit, findings, environments, sets))
      |> Enum.sort_by(&{&1.key == "live", String.downcase(&1.name)})

    %{
      unit: unit,
      findings: findings,
      open: Enum.count(findings, &(&1.status == :open)),
      places: places
    }
  end

  defp place(site, unit, findings, environments, sets) do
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

  @doc """
  `compared_words/1`'s badge colour: sky only when all are the same, orange while a
  difference is open or the new pipeline fails.
  """
  @spec compared_colour(map()) :: String.t()
  def compared_colour(%{compared: 0}), do: "gray"

  def compared_colour(%{counts: %{different: different, failing: failing}})
      when different > 0 or failing > 0,
      do: "orange"

  def compared_colour(%{counts: %{decided: 0, not_compared: 0}}), do: "sky"
  def compared_colour(_place), do: "gray"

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

  attr :place, :any, required: true, doc: "the migration's place in one environment, or nil"

  @doc "Who answers in one environment, and how the comparison there came out."
  def answers(%{place: nil} = assigns) do
    ~H"""
    <span class="text-gray-600 dark:text-gray-300">Not there</span>
    """
  end

  def answers(assigns) do
    ~H"""
    <div class="font-semibold text-gray-900 dark:text-white">
      {cond do
        @place.stopped? -> "New pipeline does not run"
        @place.site.answers == :new -> "New pipeline answers"
        true -> "Old platform answers"
      end}
    </div>
    <div class="text-xs text-gray-600 dark:text-gray-300">
      {if @place.site.done, do: "Done", else: compared_words(@place)}
    </div>
    """
  end

  attr :row, :map, required: true

  @doc "What is next for a migration, as a badge."
  def next(assigns) do
    {words, colour} = next_words(assigns.row)
    assigns = assign(assigns, words: words, colour: colour)

    ~H"""
    <.alternera_badge color={@colour}>{@words}</.alternera_badge>
    """
  end

  defp next_words(%{unit: %{pipeline_id: nil}}), do: {"Needs a pipeline", "gray"}

  defp next_words(%{unit: unit, places: places, open: open}) do
    case stopped(places) || left(places) do
      nil ->
        {"Done", "sky"}

      %{stopped?: true, name: name} ->
        {"Does not run in #{name}", "orange"}

      %{site: %{answers: :new, compare: true}} when open > 0 ->
        {"#{number(open)} to review", "orange"}

      %{site: %{answers: :new}, name: name} ->
        {"Mark #{name} as done", "sky"}

      old ->
        next_at_old(old, unit, open)
    end
  end

  defp next_at_old(%{name: name} = place, unit, open) do
    cond do
      none_compared?(place) -> {"Not compared in #{name}", "gray"}
      open > 0 -> {"#{number(open)} to review", "orange"}
      place.counts.failing > 0 -> {"Fails in #{name}, reviewed", "orange"}
      unit.compared_at == nil -> {"Can be compared", "gray"}
      place.compared == 0 -> {"Not compared in #{name}", "gray"}
      true -> {"Ready to switch #{name}", "sky"}
    end
  end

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

  attr :id, :string, required: true
  attr :rows, :list, required: true
  attr :tenant_query, :map, required: true
  attr :through, :boolean, default: false, doc: "whether to say which request each belongs to"

  @doc "Migrations as a table, a column for each environment they are in."
  def migrations_table(assigns) do
    assigns = assign(assigns, :columns, columns(assigns.rows))

    ~H"""
    <table id={@id} class="alternera-table text-sm">
      <thead>
        <tr>
          <th>Integration</th>
          <th :for={{_key, name} <- @columns}>{name}</th>
          <th :if={@through}>Through</th>
          <th>What's next</th>
        </tr>
      </thead>
      <tbody>
        <tr :for={row <- @rows} id={"migration-#{row.unit.id}"}>
          <td class="!whitespace-normal">
            <.link
              class="font-semibold text-blue-600 hover:underline dark:text-blue-400"
              navigate={href(@tenant_query, "/migrations/#{row.unit.id}")}
            >
              {row.unit.name}
            </.link>
            <div class="text-xs text-gray-600 dark:text-gray-300 break-words">
              {requests_words(row.unit)}
            </div>
          </td>
          <td :for={{key, _name} <- @columns}>
            <.answers place={Enum.find(row.places, &(&1.key == key))} />
          </td>
          <td :if={@through} class="!whitespace-normal">
            <.link
              :if={row.unit.request}
              class="text-blue-600 hover:underline dark:text-blue-400"
              navigate={href(@tenant_query, "/requests/#{row.unit.request.id}")}
            >
              {row.unit.request.title}
            </.link>
            <span :if={!row.unit.request}>This spec</span>
          </td>
          <td><.next row={row} /></td>
        </tr>
      </tbody>
    </table>
    """
  end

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
