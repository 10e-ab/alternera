defmodule Alternera.Testing.MigrationComparison do
  @moduledoc """
  Compares a migration's pipeline, as saved, with the platform it is to
  replace, on the recorded requests that belong to the migration, in every
  environment where it is switched on (`MigrationSite`'s `compare`), and keeps
  what differs as `MigrationFinding`s. Where the pipeline answers already, the
  other platform is sent copies of the requests that only read
  (`Testing.OldPlatform`), and its answers to those are compared. A request it
  handled itself is one the pipeline did not run in.

  All of them are compared at once: a finding is the pipeline's, wherever it
  showed, and is decided once.

  A comparison takes the newest requests of each and, of every finding that is open, a
  few that showed it before. A rare difference is therefore not taken for fixed
  because the newest requests happen not to have it: a finding is `:fixed` only
  when a request that had it was compared again and had it no longer. What was
  accepted or ignored stays so, found or not.

  A request the pipeline answers with an error status where the other platform
  gave none, and a step that failed, is a finding with the outcome `:failed`. A
  request whose recording has no backend call for a pipeline that makes one is not
  compared (`FlowComparison.calls_unrecorded?/1`).
  """

  require Ash.Query
  require Logger

  alias Alternera.Accounts.Tenant
  alias Alternera.Pipelines.MigrationSite
  alias Alternera.Pipelines.MigrationUnit
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Repo
  alias Alternera.Testing.FlowBatch
  alias Alternera.Testing.FlowComparison
  alias Alternera.Testing.MigrationFinding
  alias Alternera.Testing.OldPlatform

  @limit 100
  @again 3

  @type refusal :: :not_comparing | :not_allowed | :no_pipeline | term()

  @doc """
  Compares and stores. Options: `:actor` (required), who must be allowed to
  change the unit, `:limit`, how many of the newest requests of each site,
  `:quiet_seconds`, how long the copies sent are left to end, and `:progress`,
  `FlowComparison.many/4`'s. Answers the unit, its sites with their new numbers.
  """
  @spec run(MigrationUnit.t(), keyword()) :: {:ok, MigrationUnit.t()} | {:error, refusal()}
  def run(unit, opts) do
    actor = Keyword.fetch!(opts, :actor)

    with :ok <- allowed(unit, actor),
         {:ok, unit} <- Ash.get(MigrationUnit, unit.id, actor: actor, tenant: unit.tenant_id),
         {:ok, sites} <- comparing(unit, actor),
         {:ok, set} <- pipelines(unit, actor),
         {:ok, tenant} <- Ash.get(Tenant, unit.tenant_id, actor: actor),
         {:ok, known} <- findings(unit, actor),
         unit = %{unit | pipeline: set.pipeline},
         {:ok, picked} <- pick(sites, unit, again(known), actor, opts) do
      quiet = Keyword.get(opts, :quiet_seconds, OldPlatform.quiet_seconds())
      if Enum.any?(picked, &(&1.sent > 0)), do: Process.sleep(to_timeout(second: quiet))

      # A copy's flow is left its own time to end, everything else the usual.
      {copied, handled} = Enum.split_with(picked, &(&1.site.answers == :new))
      progress = Keyword.get(opts, :progress, fn _done, _total -> :ok end)
      first = ids(handled)
      then_ids = ids(copied) -- first
      total = length(first) + length(then_ids)
      base = [actor: actor, tenant: tenant, need_calls: true]

      results =
        FlowComparison.results(first, set.pipeline, set.pipelines, [
          {:progress, fn done, _total -> progress.(done, total) end} | base
        ]) ++
          FlowComparison.results(then_ids, set.pipeline, set.pipelines, [
            {:progress, fn done, _total -> progress.(length(first) + done, total) end},
            {:quiet_seconds, quiet} | base
          ]) ++ Enum.flat_map(picked, & &1.failed)

      store(
        unit,
        Enum.map(picked, &{&1.site, &1.ids ++ ids_of(&1.failed)}),
        results,
        Enum.flat_map(picked, & &1.copied)
      )
    end
  end

  defp ids(picked), do: picked |> Enum.flat_map(& &1.ids) |> Enum.uniq()
  defp ids_of(results), do: Enum.map(results, & &1.id)

  defp allowed(unit, actor) do
    if Ash.can?({unit, :update}, actor, tenant: unit.tenant_id),
      do: :ok,
      else: {:error, :not_allowed}
  end

  defp comparing(unit, actor) do
    MigrationSite
    |> Ash.Query.filter(unit_id == ^unit.id and compare == true)
    |> Ash.Query.load(reverse_site: :hostnames)
    |> Ash.read(actor: actor, tenant: unit.tenant_id)
    |> case do
      {:ok, sites} ->
        # The unit's requests, or the site, may have been changed since.
        case Enum.filter(
               sites,
               &(&1.answers == :old or MigrationSite.asks?(unit, &1.reverse_site) == :ok)
             ) do
          [] -> {:error, :not_comparing}
          sites -> {:ok, sites}
        end

      {:error, error} ->
        {:error, error}
    end
  end

  # The requests to compare at each site: the newest the other platform handled,
  # with `failed` those it could not be asked, and those of `again` that were
  # compared there before.
  defp pick(sites, unit, again, actor, opts) do
    limit = Keyword.get(opts, :limit, @limit)

    Enum.reduce_while(sites, {:ok, []}, fn site, {:ok, picked} ->
      case newest(site, unit, actor, limit) do
        {:ok, %{ids: ids, failed: failed, copied: copied, sent: sent}} ->
          here = MapSet.new(site.compared_ids -- ids_of(failed))

          before =
            Enum.flat_map(
              again,
              &(&1 |> Enum.filter(fn id -> id in here end) |> Enum.take(@again))
            )

          {:cont,
           {:ok,
            [
              %{
                site: site,
                ids: Enum.uniq(ids ++ before),
                failed: Enum.map(failed, &not_asked/1),
                copied: copied,
                sent: sent
              }
              | picked
            ]}}

        {:error, error} ->
          {:halt, {:error, error}}
      end
    end)
  end

  defp newest(%{answers: :old} = site, unit, actor, limit) do
    only = &(not OldPlatform.by_pipeline?(&1, unit.pipeline_id) and OldPlatform.handled?(&1))

    with {:ok, %{ids: ids}} <-
           FlowBatch.requests_of_site(site.reverse_site_id, unit,
             actor: actor,
             limit: limit,
             only: only
           ),
         do: {:ok, %{ids: ids, failed: [], copied: [], sent: 0}}
  end

  defp newest(site, unit, actor, limit),
    do: OldPlatform.ask(site, unit, actor: actor, limit: limit)

  # A result as `FlowBatch.run/4`'s, whose finding says why.
  defp not_asked(%{id: id, reason: reason}) do
    %{
      id: id,
      request: nil,
      outcome: :not_compared,
      reason: reason,
      findings: [
        %{
          key: "copy|#{reason}",
          outcome: :not_compared,
          where: :copy,
          part: OldPlatform.words(reason),
          name: nil
        }
      ]
    }
  end

  defp pipelines(unit, actor) do
    with {:ok, pipelines} <- Ash.read(Pipeline, actor: actor, tenant: unit.tenant_id) do
      case Enum.find(pipelines, &(&1.id == unit.pipeline_id)) do
        nil -> {:error, :no_pipeline}
        pipeline -> {:ok, %{pipeline: pipeline, pipelines: pipelines}}
      end
    end
  end

  @doc """
  What the unit's comparisons found: failures first, then what differs in the
  answer to the client, then the rest, each the most frequent first.
  """
  @spec findings(MigrationUnit.t(), term()) :: {:ok, [MigrationFinding.t()]} | {:error, term()}
  def findings(unit, actor) do
    MigrationFinding
    |> Ash.Query.filter(unit_id == ^unit.id)
    |> Ash.read(actor: actor, tenant: unit.tenant_id)
    |> case do
      {:ok, findings} ->
        {:ok, Enum.sort_by(findings, &{rank(&1), -length(&1.exchange_ids), &1.key})}

      {:error, error} ->
        Logger.error("The findings of migration #{unit.id} were not read: #{inspect(error)}")
        {:error, error}
    end
  end

  defp rank(%{outcome: :failed}), do: 0
  defp rank(%{where: "answer"}), do: 1
  defp rank(_finding), do: 2

  # The requests of each open finding.
  defp again(findings) do
    # A request that could not be copied is one the pipeline answered itself.
    for %{status: :open, exchange_ids: ids, where: where} <- findings, where != "copy", do: ids
  end

  @doc """
  Whether the last comparison at `site` was asked about what `finding` says of its
  requests: no comparison there is newer than the last that found it.
  """
  @spec current?(MigrationFinding.t(), MigrationSite.t()) :: boolean()
  def current?(_finding, %{compared_at: nil}), do: false
  def current?(%{last_seen_at: at}, site), do: DateTime.compare(at, site.compared_at) != :lt

  @doc """
  How the last comparison counts at `site` with what was decided since. A request is
  `different` while one of its findings is open, `decided` when it has findings
  and all are accepted or ignored, and `same` only without any. `failing` are those,
  of either kind, on which the pipeline fails. A finding that the last comparison had
  no request to ask about does not count.
  """
  @spec counts(MigrationSite.t(), [MigrationFinding.t()]) :: %{
          same: non_neg_integer(),
          different: non_neg_integer(),
          decided: non_neg_integer(),
          failing: non_neg_integer(),
          not_compared: non_neg_integer()
        }
  def counts(site, findings) do
    not_compared = MapSet.new(site.not_compared_ids)
    compared = site.compared_ids |> MapSet.new() |> MapSet.difference(not_compared)

    found =
      Enum.filter(
        findings,
        &(&1.status != :fixed and &1.outcome != :not_compared and current?(&1, site))
      )

    with_one = fn findings ->
      findings
      |> Enum.flat_map(& &1.exchange_ids)
      |> MapSet.new()
      |> MapSet.intersection(compared)
      |> MapSet.size()
    end

    any = with_one.(found)
    different = found |> Enum.filter(&(&1.status == :open)) |> with_one.()

    %{
      same: MapSet.size(compared) - any,
      different: different,
      decided: any - different,
      failing: found |> Enum.filter(&(&1.outcome == :failed)) |> with_one.(),
      not_compared: MapSet.size(not_compared)
    }
  end

  @doc """
  An example of each finding with its values, by the finding's id, as
  `FlowComparison.findings/4`'s rows, masked whoever `actor` is: the newest request
  that had it, run again. A finding with no example left (the request is no
  longer stored, or no longer has it) is not in the map.
  """
  @spec examples(MigrationUnit.t(), [MigrationFinding.t()], term()) ::
          {:ok, %{String.t() => map()}} | {:error, term()}
  def examples(unit, findings, actor) do
    wanted =
      for %{exchange_ids: [id | _], where: where} = finding <- findings,
          where not in ~w(copy recording),
          do: {id, finding}

    ids = wanted |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

    with {:ok, set} <- pipelines(unit, actor),
         {:ok, tenant} <- Ash.get(Tenant, unit.tenant_id, actor: actor) do
      rows =
        for %{id: id, findings: found} <-
              FlowComparison.results(ids, set.pipeline, set.pipelines,
                actor: actor,
                tenant: tenant,
                need_calls: true,
                # Compared before, so its flow had ended.
                quiet_seconds: 0
              ),
            row <- found,
            into: %{},
            do: {{id, key(row)}, row}

      {:ok,
       for {id, finding} <- wanted, row = rows[{id, finding.key}], into: %{} do
         {finding.id, row}
       end}
    end
  end

  # -- Storing -----------------------------------------------------------------

  # `copied` are requests the other platform could be asked about this time.
  defp store(unit, picked, results, copied) do
    # A request no longer stored was not compared, now or later.
    results = Enum.reject(results, &(&1.outcome == :not_compared and &1.reason == :not_read))
    at = DateTime.utc_now()
    summary = FlowBatch.add_up(results)
    not_compared = for %{outcome: :not_compared, id: id} <- results, do: id

    compared =
      for(%{id: id} <- results, do: id)
      |> MapSet.new()
      |> MapSet.difference(MapSet.new(not_compared))
      |> MapSet.union(MapSet.new(copied))

    fn ->
      # One comparison is stored at a time. What was decided while this one ran
      # is read now.
      Repo.query!("SELECT 1 FROM migration_units WHERE id = $1 FOR UPDATE", [
        Ecto.UUID.dump!(unit.id)
      ])

      with {:ok, known} <- findings(unit, system()),
           {:ok, elsewhere} <- compared_elsewhere(unit, picked),
           :ok <- each(summary.findings, &found(&1, unit, at, still(&1, known, elsewhere))),
           :ok <- each(known, &settle(&1, summary.findings, compared)),
           :ok <- each(picked, &compared(&1, results, not_compared, at)),
           {:ok, unit} <- write(unit, :compared, %{compared_at: at}),
           {:ok, unit} <- Ash.load(unit, :sites, actor: system(), tenant: unit.tenant_id) do
        unit
      else
        {:error, error} -> Repo.rollback(error)
      end
    end
    |> Repo.transaction()
    |> tap(fn
      {:error, error} ->
        Logger.error("The comparison of migration #{unit.id} was not stored: #{inspect(error)}")

      _stored ->
        :ok
    end)
  end

  defp compared({site, ids}, results, not_compared, at) do
    stored = for %{id: id} <- results, id in ids, do: id

    write(site, :compared, %{
      compared_at: at,
      compared_ids: stored,
      not_compared_ids: Enum.filter(stored, &(&1 in not_compared))
    })
  end

  # What the sites that were not compared this time had last.
  defp compared_elsewhere(unit, picked) do
    here = Enum.map(picked, fn {site, _ids} -> site.id end)

    with {:ok, %{sites: sites}} <-
           Ash.load(unit, :sites, actor: system(), tenant: unit.tenant_id) do
      {:ok,
       for(
         site <- sites,
         site.id not in here,
         id <- site.compared_ids,
         into: MapSet.new(),
         do: id
       )}
    end
  end

  # The requests of those sites that a finding still has: they were not asked.
  defp still(finding, known, elsewhere) do
    case Enum.find(known, &(&1.key == key(finding))) do
      %{status: status, exchange_ids: ids} when status != :fixed ->
        Enum.filter(ids, &(&1 in elsewhere))

      _new_or_fixed ->
        []
    end
  end

  # Ids are in the order of time.
  defp found(finding, unit, at, still) do
    MigrationFinding
    |> Ash.Changeset.for_create(
      :found,
      %{
        unit_id: unit.id,
        key: key(finding),
        outcome: outcome(finding),
        where: to_string(finding.where),
        part: finding.part,
        name: name(finding),
        exchange_ids: Enum.sort(Enum.uniq(finding.ids ++ still), :desc),
        last_seen_at: at
      },
      actor: system(),
      tenant: unit.tenant_id
    )
    |> Ash.create()
  end

  # A status that differs has both sides, each an integer as text: `FlowDiff`
  # compares statuses only when both exchanges were answered, and otherwise
  # gives a gap, whose outcome is `:not_compared`.
  defp outcome(%{where: :answer, part: "Status", outcome: :different, old: old, new: new}) do
    if error?(new) and class(new) > class(old), do: :failed, else: :different
  end

  defp outcome(%{outcome: outcome}), do: outcome

  defp error?(status), do: class(status) >= 4
  defp class(status), do: div(String.to_integer(status), 100)

  defp name(%{where: :answer, part: "Status", outcome: :different, old: old, new: new}),
    do: "#{old} → #{new}"

  defp name(%{name: name}), do: name

  # A finding known from before: found again, or gone from requests that had it.
  defp settle(known, found, compared) do
    found? = Enum.any?(found, &(key(&1) == known.key))

    cond do
      found? and known.status == :fixed ->
        write(known, :set_status, %{status: :open})

      found? or known.status != :open ->
        {:ok, known}

      Enum.any?(known.exchange_ids, &(&1 in compared)) ->
        write(known, :set_status, %{status: :fixed})

      true ->
        {:ok, known}
    end
  end

  defp write(record, action, attrs) do
    record
    |> Ash.Changeset.for_update(action, attrs, actor: system(), tenant: record.tenant_id)
    |> Ash.update()
  end

  # A field's path may be longer than an index takes.
  defp key(%{key: key}) when byte_size(key) > 1_000,
    do: "sha256:" <> Base.encode16(:crypto.hash(:sha256, key), case: :lower)

  defp key(%{key: key}), do: key

  defp each(items, fun) do
    Enum.reduce_while(items, :ok, fn item, :ok ->
      case fun.(item) do
        {:ok, _record} -> {:cont, :ok}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  defp system, do: Alternera.SystemActor.new()
end
