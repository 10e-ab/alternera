defmodule Alternera.Mcp.MigrationTools do
  @moduledoc """
  MCP tools for migrations (`Pipelines.MigrationUnit`): where each stands, what
  its pipeline does differently, and what the Migrations page does about it:
  making and changing one, comparing, deciding differences and switching who
  answers.

  Each runs as the key's user under the resources' own policies, and says a
  migration's state in the page's words (`Testing.MigrationState`). Every member
  reads; the values of a difference are for who may change the migration, as on
  the page, and are masked whoever that is (`MigrationComparison.examples/3`).

  `switch_migration` moves live traffic: the assistant's user is asked each time
  (`Assistant.RequestWork.always_asks?/3`).
  """

  use Ash.Resource,
    domain: Alternera.Mcp,
    authorizers: [Ash.Policy.Authorizer],
    fragments: [Alternera.Mcp.ApiRoutes]

  require Logger

  alias Alternera.Intakes.MigrationProposal
  alias Alternera.Intakes.Submissions
  alias Alternera.Mcp.SpecRefs
  alias Alternera.Mcp.ToolFailure
  alias Alternera.Pipelines.Explore
  alias Alternera.Pipelines.MigrationUnit
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Private
  alias Alternera.Proxy.ReverseSite
  alias Alternera.Testing.MigrationComparison
  alias Alternera.Testing.MigrationState

  # Rows of one list; failures come first.
  @max_rows 30
  @value_max 200

  @migration_doc "Id or name"
  @sites_doc "Reverse sites (id, name or host), one per environment"
  @conditions_doc "Which requests, as a pipeline's conditions; none: all of the sites'"

  json_api do
    type "migration-operation"

    routes do
      base "/tenants/:tenant_id"
      route :get, "/migrations", :list_migrations
      route :get, "/migrations/:migration", :get_migration
      route :post, "/migrations", :create_migration
      route :patch, "/migrations/:migration", :update_migration
      route :post, "/migrations/:migration/compare", :compare_migration
      route :post, "/migrations/:migration/decisions", :decide_migration_differences
      route :post, "/migrations/:migration/switch", :switch_migration
    end
  end

  actions do
    action :list_migrations, :map do
      description "Where each migration stands, per environment."

      run fn _input, context ->
        with_context(context, "list_migrations", fn tenant_id, actor ->
          with {:ok, rows} <- read(MigrationUnit, tenant_id, actor),
               do: {:ok, %{migrations: Enum.map(rows, &migration(&1, actor))}}
        end)
      end
    end

    action :get_migration, :map do
      description "One migration with its differences."

      argument :migration, :string do
        description @migration_doc
        allow_nil? false
      end

      argument :status, :atom do
        description "Which differences: open (default), accepted, ignored, fixed or all"
        default :open
        constraints one_of: [:open, :accepted, :ignored, :fixed, :all]
      end

      argument :environment, :string, description: "Only its differences there"

      run fn input, context ->
        with_context(context, "get_migration", fn tenant_id, actor ->
          args = input.arguments

          with {:ok, row} <- find(args.migration, tenant_id, actor),
               {:ok, places} <- MigrationState.places(row, args[:environment]) do
            {:ok,
             row |> migration(actor, true) |> Map.merge(differences(row, places, args, actor))}
          end
        end)
      end
    end

    action :create_migration, :map do
      description "Start a migration."

      argument :name, :string do
        description "The integration"
        allow_nil? false
      end

      argument :sites, {:array, :string} do
        description @sites_doc
        allow_nil? false
      end

      argument :conditions, {:array, :map} do
        description @conditions_doc
        default []
      end

      argument :pipeline, :string, description: "The new pipeline, id or name; can come later"
      argument :request, :string, description: "Id of the request it is done for"
      argument :spec, :string, description: "Or the spec it carries out, id or name"

      run fn input, context ->
        with_context(context, "create_migration", fn tenant_id, actor ->
          with {:ok, attrs} <- attrs(input.arguments, tenant_id, actor),
               {:ok, unit} <- write(MigrationUnit, :create, attrs, tenant_id, actor),
               do: result(unit.id, tenant_id, actor)
        end)
      end
    end

    action :update_migration, :map do
      description "Change a migration; omitted fields stay."

      argument :migration, :string do
        description @migration_doc
        allow_nil? false
      end

      argument :name, :string, description: "Name"
      argument :sites, {:array, :string}, description: @sites_doc
      argument :conditions, {:array, :map}, description: @conditions_doc

      argument :pipeline, :string do
        description "Id or name; empty takes it away"
        constraints allow_empty?: true
      end

      argument :request, :string do
        description "Request id; empty takes it away"
        constraints allow_empty?: true
      end

      argument :spec, :string do
        description "Spec id or name; empty takes it away"
        constraints allow_empty?: true
      end

      argument :compare, :map, description: "Compare on or off: {environment: true or false}"

      run fn input, context ->
        with_context(context, "update_migration", fn tenant_id, actor ->
          args = input.arguments

          with {:ok, row} <- find(args.migration, tenant_id, actor),
               {:ok, attrs} <- attrs(args, tenant_id, actor),
               {:ok, _unit} <- update_unit(row.unit, attrs, tenant_id, actor),
               {:ok, row} <- find(row.unit.id, tenant_id, actor),
               :ok <- set_compare(row, args[:compare] || %{}, attrs != %{}, tenant_id, actor),
               do: result(row.unit.id, tenant_id, actor)
        end)
      end
    end

    action :compare_migration, :map do
      description "Compare a migration's pipeline with the old platform and keep what differs."

      argument :migration, :string do
        description @migration_doc
        allow_nil? false
      end

      run fn input, context ->
        with_context(context, "compare_migration", fn tenant_id, actor ->
          with {:ok, before} <- find(input.arguments.migration, tenant_id, actor),
               {:ok, _unit} <- run_comparison(before.unit, actor),
               {:ok, row} <- find(before.unit.id, tenant_id, actor) do
            {:ok, row |> migration(actor) |> Map.merge(changes(before, row))}
          end
        end)
      end
    end

    action :decide_migration_differences, :map do
      description "Accept, ignore or open again differences of a migration."

      argument :migration, :string do
        description @migration_doc
        allow_nil? false
      end

      argument :decisions, {:array, :map} do
        description "[{difference: id, decision: accepted, ignored or open}]"
        allow_nil? false
        constraints min_length: 1, max_length: 50
      end

      argument :confirm_failure, :boolean do
        description "The user agreed that clients get the failing answer"
        default false
      end

      run fn input, context ->
        with_context(context, "decide_migration_differences", fn tenant_id, actor ->
          args = input.arguments

          with {:ok, row} <- find(args.migration, tenant_id, actor),
               {:ok, decisions} <- decisions(row, args.decisions, args.confirm_failure == true),
               :ok <- decide(row.unit, decisions, actor),
               do: result(row.unit.id, tenant_id, actor)
        end)
      end
    end

    action :switch_migration, :map do
      description "Change who answers a migration's requests in one environment."

      argument :migration, :string do
        description @migration_doc
        allow_nil? false
      end

      argument :environment, :string do
        description "Its name, as get_migration gives it"
        allow_nil? false
      end

      argument :to, :atom do
        description "new_pipeline or old_platform: who answers. done or not_done: whether the old platform is no longer needed there"
        allow_nil? false
        constraints one_of: [:new_pipeline, :old_platform, :done, :not_done]
      end

      run fn input, context ->
        with_context(context, "switch_migration", fn tenant_id, actor ->
          args = input.arguments

          with {:ok, row} <- find(args.migration, tenant_id, actor),
               {:ok, [place]} <- MigrationState.places(row, args.environment),
               {:ok, action, attrs} <- switch(place, args.to),
               {:ok, _site} <- write(place.site, action, attrs, tenant_id, actor),
               do: result(row.unit.id, tenant_id, actor)
        end)
      end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy action([:list_migrations, :get_migration]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}
    end

    policy action([
             :create_migration,
             :update_migration,
             :compare_migration,
             :decide_migration_differences,
             :switch_migration
           ]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer]}
    end
  end

  # ── reading ───────────────────────────────────────────────────────────

  defp with_context(context, name, fun) do
    tenant_id = context.tenant || raise "Tenant context required"
    fun.(tenant_id, Map.get(context, :actor))
  rescue
    error ->
      Logger.error("Error in #{name}: #{Exception.message(error)}")
      ToolFailure.rescued(error)
  end

  defp read(query, tenant_id, actor) do
    # Logged by the read.
    with {:error, _error} <- MigrationState.read(query, tenant: tenant_id, actor: actor),
         do: {:error, "The migrations could not be read"}
  end

  defp find(migration, tenant_id, actor),
    do: MigrationState.find(migration, tenant: tenant_id, actor: actor)

  defp result(id, tenant_id, actor),
    do: with({:ok, row} <- find(id, tenant_id, actor), do: {:ok, migration(row, actor)})

  # ── answers ───────────────────────────────────────────────────────────

  defp migration(%{unit: unit} = row, actor, counted? \\ false) do
    %{
      id: unit.id,
      name: unit.name,
      next: MigrationState.todo(row),
      open_differences: row.open,
      environments: Enum.map(row.places, &environment(&1, row, actor, counted?))
    }
    |> put_some(:conditions, unit.conditions)
    |> put_some(:pipeline, unit.pipeline && Map.take(unit.pipeline, [:id, :name, :enabled]))
    |> put_some(:request, unit.request && Map.take(unit.request, [:id, :title]))
    |> put_some(:spec, unit.spec && Map.take(unit.spec, [:id, :name]))
  end

  defp environment(%{site: site} = place, %{unit: unit}, actor, counted?) do
    old? = site.answers == :old

    %{
      environment: place.name,
      host: place.host,
      answers: if(old?, do: "old_platform", else: "new_pipeline"),
      compare: site.compare,
      comparison: MigrationState.compared_words(place)
    }
    |> put_some(:compared_at, site.compared_at)
    |> put_some(:done, site.done)
    |> put_some(:pipeline_does_not_run, place.stopped?)
    |> put_some(:switch_blocked, place.blocked && elem(place.blocked, 1))
    |> put_some(:before_switch, old? && MigrationState.before_switch(place))
    # Looks through the site's traffic, so for one migration and not for a list.
    |> put_some(
      :recorded,
      (counted? and site.compared_at == nil) &&
        MigrationState.recorded_words(MigrationState.recorded(site.reverse_site_id, unit, actor))
    )
  end

  defp differences(row, places, args, actor) do
    everywhere? = args[:environment] in [nil, ""]

    wanted =
      Enum.filter(row.findings, fn finding ->
        (args.status in [nil, :all] or finding.status == args.status) and
          (everywhere? or MigrationState.seen_in(finding, places) != [])
      end)

    {shown, left_out} = Enum.split(wanted, @max_rows)
    values = values(row.unit, shown, actor)

    %{
      differences: Enum.map(shown, &(&1 |> difference(places) |> Map.merge(values[&1.id] || %{})))
    }
    |> put_some(:differences_left_out, left_out != [] && length(left_out))
  end

  defp difference(finding, places) do
    seen_in =
      for %{place: place, ids: ids} <- MigrationState.seen_in(finding, places),
          do: "#{place.name}: #{length(ids)} of #{MigrationState.requests(place.compared)}"

    %{
      id: finding.id,
      what: MigrationState.title(finding),
      where: MigrationState.where(finding),
      outcome: finding.outcome,
      status: finding.status
    }
    |> put_some(:requests, seen_in)
    |> put_some(:example, List.first(finding.exchange_ids))
    |> put_some(:decided_by, finding.status in [:accepted, :ignored] && finding.decided_by_name)
    |> put_some(:decided_at, finding.status in [:accepted, :ignored] && finding.decided_at)
  end

  # Each is a run of the pipeline, for who may do that. A fixed one has none.
  defp values(%{pipeline_id: nil}, _findings, _actor), do: %{}

  defp values(unit, findings, actor) do
    with true <- Ash.can?({unit, :update}, actor, tenant: unit.tenant_id),
         [_ | _] = findings <- Enum.reject(findings, &(&1.status == :fixed)),
         {:ok, examples} <- MigrationComparison.examples(unit, findings, actor) do
      Map.new(examples, fn {id, row} ->
        {id,
         %{}
         |> put_some(:old, cut(row.old))
         |> put_some(:new, cut(row.new))
         |> put_some(:diff, cut(row[:diff]))}
      end)
    else
      {:error, error} ->
        Logger.warning("Migration #{unit.id}: no values for its differences: #{inspect(error)}")
        %{}

      _not_allowed_or_none ->
        %{}
    end
  end

  defp cut(value) when is_binary(value) do
    if String.length(value) > @value_max,
      do: String.slice(value, 0, @value_max) <> "…",
      else: value
  end

  defp cut(value), do: value

  defp put_some(map, _key, value) when value in [nil, false, []], do: map
  defp put_some(map, key, value), do: Map.put(map, key, value)

  # ── writing ───────────────────────────────────────────────────────────

  defp write(record, action, attrs, tenant_id, actor) do
    opts = [actor: actor, tenant: tenant_id]

    result =
      if action == :create,
        do: record |> Ash.Changeset.for_create(action, attrs, opts) |> Ash.create(),
        else: record |> Ash.Changeset.for_update(action, attrs, opts) |> Ash.update()

    with {:error, error} <- result do
      Logger.warning("A migration's #{action} was refused: #{inspect(error)}")
      {:error, MigrationState.refusal(error)}
    end
  end

  defp update_unit(unit, attrs, _tenant_id, _actor) when attrs == %{}, do: {:ok, unit}

  defp update_unit(unit, attrs, tenant_id, actor),
    do: write(unit, :update, attrs, tenant_id, actor)

  # The arguments that were given, as the resource takes them.
  defp attrs(%{request: "" <> request, spec: "" <> spec}, _tenant_id, _actor)
       when request != "" and spec != "",
       do: {:error, "A migration belongs to a request or to a spec, not to both"}

  defp attrs(args, tenant_id, actor) do
    args
    |> Map.take([:name, :sites, :conditions, :pipeline, :request, :spec])
    |> Map.reject(fn {_name, value} -> is_nil(value) end)
    |> Enum.reduce_while({:ok, %{}}, fn {name, value}, {:ok, attrs} ->
      case attr(name, value, tenant_id, actor) do
        {:ok, attr} -> {:cont, {:ok, Map.merge(attrs, attr)}}
        {:error, message} -> {:halt, {:error, message}}
      end
    end)
  end

  defp attr(:name, name, _tenant_id, _actor), do: {:ok, %{name: name}}
  defp attr(:conditions, conditions, _tenant_id, _actor), do: {:ok, %{conditions: conditions}}

  defp attr(:sites, sites, tenant_id, actor) do
    with {:ok, known} <- all(Ash.Query.load(ReverseSite, :hostnames), tenant_id, actor) do
      sites
      |> Enum.reduce_while({:ok, []}, fn wanted, {:ok, ids} ->
        case site(known, wanted) do
          {:ok, site} -> {:cont, {:ok, [site.id | ids]}}
          {:error, message} -> {:halt, {:error, message}}
        end
      end)
      |> then(&with {:ok, ids} <- &1, do: {:ok, %{site_ids: Enum.reverse(ids)}})
    end
  end

  defp attr(:pipeline, "", _tenant_id, _actor), do: {:ok, %{pipeline_id: nil}}

  defp attr(:pipeline, name, tenant_id, actor) do
    with {:ok, pipelines} <- all(Pipeline, tenant_id, actor),
         {:ok, pipeline} <-
           pipelines |> Enum.reject(&Private.private?/1) |> Explore.find_pipeline(name),
         do: {:ok, %{pipeline_id: pipeline.id}}
  end

  # It belongs to one of the two.
  defp attr(:request, "", _tenant_id, _actor), do: {:ok, %{request_id: nil}}

  defp attr(:request, id, tenant_id, actor) do
    with {:ok, id} <- Ecto.UUID.cast(String.trim(id)),
         {:ok, %{} = request} <- Submissions.get(tenant_id, actor, id) do
      {:ok, %{request_id: request.id, spec_id: nil}}
    else
      {:error, error} ->
        Logger.error("Request #{id} of a migration was not read: #{inspect(error)}")
        {:error, "The request could not be read"}

      _none ->
        {:error, "No request has the id #{inspect(id)}"}
    end
  end

  defp attr(:spec, "", _tenant_id, _actor), do: {:ok, %{spec_id: nil}}

  defp attr(:spec, name, tenant_id, actor) do
    with {:ok, id} <- SpecRefs.spec(tenant_id, actor, name),
         do: {:ok, %{spec_id: id, request_id: nil}}
  end

  # A host belongs to one site, so it is looked for first.
  defp site(sites, wanted) do
    host = wanted |> String.trim() |> String.downcase()

    case Enum.find(sites, fn site -> Enum.any?(site.hostnames, &(String.downcase(&1) == host)) end) do
      nil -> SpecRefs.pick(sites, wanted, "reverse site")
      site -> {:ok, site}
    end
  end

  defp all(query, tenant_id, actor) do
    with {:error, error} <- Ash.read(query, actor: actor, tenant: tenant_id) do
      Logger.error("What a migration names was not read: #{inspect(error)}")
      {:error, "What the migration names could not be read"}
    end
  end

  # Every environment is known before the first is set.
  defp set_compare(row, compare, changed?, tenant_id, actor) do
    with {:ok, sites} <- compare_sites(row, compare) do
      sites
      |> Enum.reduce_while([], fn {place, on?}, set ->
        case write(place.site, :compare, %{compare: on?}, tenant_id, actor) do
          {:ok, _site} ->
            {:cont, [place.name | set]}

          {:error, message} ->
            {:halt, {:error, set_before(set) <> "Compare in #{place.name}: #{message}"}}
        end
      end)
      |> then(&if is_list(&1), do: :ok, else: &1)
    end
    |> then(fn
      {:error, message} when changed? -> {:error, "The rest was saved. #{message}"}
      other -> other
    end)
  end

  defp set_before([]), do: ""
  defp set_before(names), do: "Compare was set in #{Enum.join(names, ", ")}. "

  defp compare_sites(row, compare) do
    Enum.reduce_while(compare, {:ok, []}, fn {environment, on?}, {:ok, sites} ->
      with true <- is_boolean(on?) || {:error, "compare takes {environment: true or false}"},
           true <- environment != "" || {:error, "compare names an environment"},
           {:ok, [place]} <- MigrationState.places(row, to_string(environment)) do
        {:cont, {:ok, [{place, on?} | sites]}}
      else
        {:error, message} -> {:halt, {:error, message}}
      end
    end)
  end

  defp run_comparison(unit, actor) do
    case MigrationComparison.run(unit, actor: actor) do
      {:ok, unit} ->
        {:ok, unit}

      {:error, :not_comparing} ->
        {:error, "Compare is off in every environment: turn it on with update_migration first"}

      {:error, reason} ->
        Logger.warning("Migration #{unit.id} was not compared: #{inspect(reason)}")
        {:error, MigrationState.compare_refusal(reason)}
    end
  end

  # What a comparison found that was not open before, and what it no longer finds.
  defp changes(before, row) do
    status = Map.new(before.findings, &{&1.id, &1.status})

    {new, fixed} =
      {Enum.filter(row.findings, &(&1.status == :open and status[&1.id] != :open)),
       Enum.filter(row.findings, &(&1.status == :fixed and status[&1.id] != :fixed))}

    {shown, left_out} = Enum.split(new, @max_rows)

    %{new_differences: Enum.map(shown, &difference(&1, row.places))}
    |> put_some(:new_differences_left_out, left_out != [] && length(left_out))
    |> put_some(:fixed, Enum.map(fixed, &MigrationState.title/1))
  end

  # ── deciding ──────────────────────────────────────────────────────────

  # All are looked at before the first is decided.
  defp decisions(row, decisions, confirmed?) do
    known = Map.new(row.findings, &{&1.id, &1})

    decisions
    |> Enum.reduce_while({:ok, []}, fn decision, {:ok, decided} ->
      id = decision["difference"] || decision[:difference]
      to = to_string(decision["decision"] || decision[:decision])

      case may_decide(known[id], to, confirmed?) do
        :ok -> {:cont, {:ok, [{known[id], to} | decided]}}
        {:error, message} -> {:halt, {:error, "Nothing was decided. #{inspect(id)}: #{message}"}}
      end
    end)
    |> then(&with {:ok, decided} <- &1, do: {:ok, Enum.reverse(decided)})
  end

  defp may_decide(nil, _to, _confirmed?), do: {:error, "this migration has no such difference"}

  defp may_decide(_finding, to, _confirmed?) when to not in ~w(accepted ignored open),
    do: {:error, "the decision is accepted, ignored or open"}

  defp may_decide(%{status: :fixed}, _to, _confirmed?),
    do: {:error, "it is fixed, so there is nothing to decide"}

  defp may_decide(%{where: where}, "accepted", _confirmed?) when where in ~w(copy recording),
    do: {:error, "it was not compared, so there is no new way to accept"}

  defp may_decide(%{outcome: :failed} = finding, to, false) when to != "open" do
    {:error,
     "#{MigrationState.title(finding)}: the new pipeline fails here. Ask the user whether " <>
       "clients are meant to get that, then call again with confirm_failure"}
  end

  defp may_decide(_finding, _to, _confirmed?), do: :ok

  defp decide(unit, decisions, actor) do
    decisions
    |> Enum.with_index()
    |> Enum.reduce_while(:ok, fn {{finding, to}, before}, :ok ->
      # Logged there.
      case MigrationProposal.decide(unit, finding, to, actor) do
        {:ok, _finding} ->
          {:cont, :ok}

        {:error, message} ->
          {:halt,
           {:error,
            "#{MigrationState.title(finding)} was not decided: #{message} " <>
              "(#{before} of #{length(decisions)} were decided before it)"}}
      end
    end)
  end

  # ── switching ─────────────────────────────────────────────────────────

  defp switch(%{site: %{answers: :new}, name: name}, :new_pipeline),
    do: {:error, "The new pipeline answers in #{name} already"}

  defp switch(%{site: %{answers: :old}, name: name}, :old_platform),
    do: {:error, "The old platform answers in #{name} already"}

  defp switch(_place, :new_pipeline), do: {:ok, :answer, %{answers: :new}}
  defp switch(_place, :old_platform), do: {:ok, :answer, %{answers: :old}}
  defp switch(_place, :done), do: {:ok, :finish, %{done: true}}
  defp switch(_place, :not_done), do: {:ok, :finish, %{done: false}}
end
