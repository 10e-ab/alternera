defmodule Alternera.ExportImport.Picks do
  @moduledoc """
  An export of chosen records: what the Export page ticks, what
  `POST …/export/selection` is sent, and one record on its own.

  `picks` holds record ids by kind (`kinds/0`), and beside them:

    * `"groups"`: the groups exported whole (`groups/0`);
    * `"settings"`: the names of the tenant settings' sections;
    * `"variable_values"`: `false` leaves the plain variables' values out
      of `requires`.

  `resolve/3` makes them of what an API client sends, who may name a
  record instead of giving its id and is told of anything that names
  nothing. `export/3` reads each record as the actor, so an id the actor
  may not read exports nothing.

  A request goes with its conversation, documents, tasks and request type;
  a system with its conversation, documents and the tasks set on the system
  itself; a person with their conversation and documents; a spec with its
  scenarios, links and the tests that prove them, by name.
  """

  require Ash.Query

  alias Alternera.Accounts.EffectiveRole
  alias Alternera.Accounts.Tenant

  alias Alternera.ExportImport.{
    AlertRecords,
    Archive,
    ConversationRecords,
    Exporter,
    IntakeRecords,
    ResourceRecords,
    SpecRecords,
    StepFiles,
    TenantResources,
    WorkRecords
  }

  alias Alternera.Intakes.Intake
  alias Alternera.Landscape.ExternalSystem
  alias Alternera.Landscape.Person
  alias Alternera.MaskingAccess
  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Pipelines.CallTargets
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Recipes
  alias Alternera.Pipelines.Schema
  alias Alternera.RecordRef
  alias Alternera.Specs.Spec
  alias Alternera.Testing.Test, as: TestResource
  alias Alternera.Testing.TestMasking

  @words %{
    "pipelines" => "pipeline",
    "tests" => "test",
    "recipes" => "recipe",
    "schemas" => "schema",
    "api_definitions" => "API definition",
    "specs" => "spec",
    "requests" => "request",
    "systems" => "system",
    "people" => "person"
  }
  @kinds ~w(pipelines tests recipes schemas api_definitions specs requests systems people)

  # `TenantResources`' groups by the name a selection gives them.
  @resource_groups %{
    "environments" => :environments,
    "variables" => :tenant_variables,
    "usage_plans" => :usage_plans,
    "trusted_issuers" => :trusted_issuers,
    "reverse_sites" => :reverse_sites,
    "clients" => :clients,
    "dismissed_hosts" => :dismissed_hosts
  }
  @groups ~w(environments variables usage_plans trusted_issuers reverse_sites clients
             dismissed_hosts resources request_types other_tasks alerts alert_rules)

  @options ~w(groups settings variable_values linked_pipelines)

  @type picks :: %{optional(String.t()) => term()}
  @type refusal ::
          {:invalid | :forbidden | :not_found | :ambiguous | :too_large, String.t()}

  @doc "The kinds whose records are picked one by one."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @doc """
  The groups exported whole: `TenantResources`' groups, the resource
  packages' records, every request type, the tasks on neither a request
  nor a system, the alerts with their Solved before entries, and the alert
  rules' settings.
  """
  @spec groups() :: [String.t()]
  def groups, do: @groups

  @doc "The names of the sections of `tenant`'s exported settings."
  @spec settings_sections(map()) :: [String.t()]
  def settings_sections(tenant) do
    tenant
    |> Exporter.export_settings()
    |> Map.drop(["format_version", "resource_type"])
    |> Map.keys()
    |> Enum.sort()
  end

  @doc "The ids of the pipelines a request (with its `links` loaded) links to or its flows name."
  @spec request_pipeline_ids(map()) :: [String.t()]
  def request_pipeline_ids(request) do
    linked = for %{kind: :pipeline, target_id: id} <- request.links, do: to_string(id)
    named = for %{"pipeline_id" => id} <- request.flows || [], is_binary(id), do: id
    Enum.uniq(linked ++ named)
  end

  @doc """
  Whether `actor` may export anything of the tenant: a tenant admin or a
  developer (or the system). A log viewer reads the tenant and takes no
  copy of it away. Every way out asks this: the Export page and its
  downloads, the API's exports, a release's file, a resource's CSV, a
  request as Markdown, the compiled tests' source and the key exchange
  inventory; the MCP tools' policies hold the same roles. Reading one
  recorded body or one attached file is reading, not exporting.

  `memberships` are those a mount has read already (`EffectiveRole.fetch/3`).
  """
  @spec may_export?(term(), String.t() | nil, [struct()] | nil) :: boolean()
  def may_export?(actor, tenant_id, memberships \\ nil)
  def may_export?(%{system: true}, _tenant_id, _memberships), do: true
  def may_export?(_actor, nil, _memberships), do: false

  def may_export?(actor, tenant_id, memberships) do
    # A failed read is logged by `EffectiveRole` and answers no.
    case EffectiveRole.fetch(actor, tenant_id, memberships) do
      {:ok, role} -> role in [:super_admin, :tenant_admin, :developer]
      {:error, _reason} -> false
    end
  end

  @doc "What someone who `may_export?/2` not is told."
  @spec export_refusal() :: String.t()
  def export_refusal, do: "Exporting needs the developer or tenant admin role"

  @doc """
  Whether `actor` may export the clients: `TenantResources.export/2` reads
  without policies, and their own read policy (`Accounts.Client`) admits a
  tenant admin or a developer.
  """
  @spec reads_clients?(term(), String.t()) :: boolean()
  def reads_clients?(actor, tenant_id),
    do: EffectiveRole.one_of?(actor, tenant_id, [:tenant_admin, :developer])

  @doc """
  Whether `actor` may export the trusted issuers and the clients' JWT
  subjects: a tenant admin alone (`Accounts.TrustedIssuer`,
  `Accounts.ClientJwtSubject`).
  """
  @spec reads_trusted_issuers?(term(), String.t()) :: boolean()
  def reads_trusted_issuers?(actor, tenant_id),
    do: EffectiveRole.one_of?(actor, tenant_id, [:tenant_admin])

  # ---- What a client asks for ----------------------------------------------------

  @doc """
  The picks `params` asks for, each record found by id or by name
  (`RecordRef`) among those `actor` may read.

  A key, group or settings section that does not exist, a record that is
  not found, a group the actor may not read and an empty selection are each
  refused: a script that misspelled a name must not get an archive without
  the record. `"settings": true` stands for every section. The pipelines
  the picked ones call, and those a picked request links to, are added, as
  the Export page adds them; `"linked_pipelines": false` leaves them out.
  """
  @spec resolve(String.t(), term(), map()) :: {:ok, picks()} | {:error, refusal() | term()}
  def resolve(tenant_id, actor, params) do
    with :ok <- known_keys(params),
         {:ok, values?} <- flag(params, "variable_values"),
         {:ok, linked?} <- flag(params, "linked_pipelines"),
         {:ok, groups} <- group_picks(params, tenant_id, actor),
         {:ok, settings} <- settings_picks(params, tenant_id, actor),
         {:ok, ids} <- record_picks(params, tenant_id, actor),
         :ok <- something_picked(ids, groups, settings),
         {:ok, pipelines} <- with_linked(linked?, ids, tenant_id, actor) do
      {:ok,
       Map.merge(ids, %{
         "pipelines" => pipelines,
         "groups" => groups,
         "settings" => settings,
         "variable_values" => values?
       })}
    end
  end

  defp known_keys(params) do
    case Enum.sort(Map.keys(params)) -- (@kinds ++ @options) do
      [] ->
        :ok

      unknown ->
        invalid(
          "Unknown #{Enum.join(unknown, ", ")}: expected #{Enum.join(@kinds ++ @options, ", ")}"
        )
    end
  end

  defp flag(params, key) do
    case Map.get(params, key, true) do
      value when is_boolean(value) -> {:ok, value}
      _other -> invalid("#{key} must be true or false")
    end
  end

  # A list of texts, or one text.
  defp texts(params, key) do
    case Map.get(params, key) do
      nil -> {:ok, []}
      text when is_binary(text) -> {:ok, [text]}
      list when is_list(list) -> if Enum.all?(list, &is_binary/1), do: {:ok, list}, else: :error
      _other -> :error
    end
    |> case do
      :error -> invalid("#{key} must be a list of texts")
      ok -> ok
    end
  end

  defp group_picks(params, tenant_id, actor) do
    with {:ok, groups} <- texts(params, "groups"),
         :ok <- among(groups, @groups, "group"),
         :ok <-
           readable(
             "clients" in groups and not reads_clients?(actor, tenant_id),
             "clients",
             "a tenant admin or a developer"
           ),
         :ok <-
           readable(
             "trusted_issuers" in groups and not reads_trusted_issuers?(actor, tenant_id),
             "trusted issuers",
             "a tenant admin"
           ) do
      {:ok, Enum.uniq(groups)}
    end
  end

  defp readable(false, _what, _who), do: :ok

  defp readable(true, what, who),
    do: {:error, {:forbidden, "The #{what} can be exported by #{who} only"}}

  defp settings_picks(%{"settings" => false}, _tenant_id, _actor), do: {:ok, []}

  defp settings_picks(%{"settings" => true}, tenant_id, actor) do
    with {:ok, tenant} <- tenant(tenant_id, actor), do: {:ok, settings_sections(tenant)}
  end

  defp settings_picks(params, tenant_id, actor) do
    with {:ok, [_ | _] = names} <- texts(params, "settings"),
         {:ok, tenant} <- tenant(tenant_id, actor),
         :ok <- among(names, settings_sections(tenant), "settings section") do
      {:ok, Enum.uniq(names)}
    end
  end

  defp among(names, known, what) do
    case Enum.uniq(names) -- known do
      [] ->
        :ok

      unknown ->
        invalid(
          "Unknown #{what} #{Enum.map_join(unknown, ", ", &inspect/1)}: " <>
            "expected one of #{Enum.join(known, ", ")}"
        )
    end
  end

  defp record_picks(params, tenant_id, actor) do
    Enum.reduce_while(@kinds, {:ok, %{}}, fn kind, {:ok, acc} ->
      with {:ok, refs} <- texts(params, kind),
           {:ok, ids} <- find_all(kind, refs, tenant_id, actor) do
        {:cont, {:ok, Map.put(acc, kind, ids)}}
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp find_all(_kind, [], _tenant_id, _actor), do: {:ok, []}

  defp find_all(kind, refs, tenant_id, actor) do
    with {:ok, rows} <- rows(kind, tenant_id, actor) do
      Enum.reduce_while(refs, {:ok, []}, fn ref, {:ok, ids} ->
        case RecordRef.pick(rows, ref, @words[kind]) do
          {:ok, row} -> {:cont, {:ok, Enum.uniq(ids ++ [to_string(row.id)])}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
    end
  end

  defp something_picked(ids, [], []) do
    if Enum.all?(ids, fn {_kind, picked} -> picked == [] end),
      do: invalid("Nothing to export: name at least one record, group or settings section"),
      else: :ok
  end

  defp something_picked(_ids, _groups, _settings), do: :ok

  defp with_linked(false, ids, _tenant_id, _actor), do: {:ok, ids["pipelines"]}

  defp with_linked(true, %{"pipelines" => [], "requests" => []}, _tenant_id, _actor),
    do: {:ok, []}

  defp with_linked(true, ids, tenant_id, actor) do
    with {:ok, pipelines} <- Ash.read(Pipeline, actor: actor, tenant: tenant_id),
         {:ok, requests} <-
           Intake
           |> Ash.Query.select([:id, :flows])
           |> Ash.Query.load(:links)
           |> read_ids(ids["requests"], actor, tenant_id) do
      calls = Map.new(pipelines, &{to_string(&1.id), CallTargets.called_ids(&1)})
      linked = Enum.flat_map(requests, &request_pipeline_ids/1)
      {:ok, reach(ids["pipelines"] ++ linked, calls, [])}
    end
  end

  # `ids` and every pipeline they call, at any depth, each once and only
  # one the tenant has.
  defp reach([], _calls, seen), do: Enum.reverse(seen)

  defp reach([id | rest], calls, seen) do
    if id in seen or not Map.has_key?(calls, id),
      do: reach(rest, calls, seen),
      else: reach(calls[id] ++ rest, calls, [id | seen])
  end

  # The records of a kind as `RecordRef` chooses among them.
  defp rows("recipes", tenant_id, _actor) do
    with {:ok, recipes} <- Recipes.list(tenant_id),
         do: {:ok, Enum.map(recipes, &%{id: &1.id, name: &1.title, key: &1.slug})}
  end

  defp rows("requests", tenant_id, actor) do
    with {:ok, requests} <- read_fields(Intake, [:id, :title], tenant_id, actor),
         do: {:ok, Enum.map(requests, &%{id: &1.id, name: &1.title})}
  end

  defp rows("systems", tenant_id, actor),
    do: read_fields(ExternalSystem, [:id, :name, :key], tenant_id, actor)

  defp rows(kind, tenant_id, actor),
    do: read_fields(resource(kind), [:id, :name], tenant_id, actor)

  defp resource("pipelines"), do: Pipeline
  defp resource("tests"), do: TestResource
  defp resource("schemas"), do: Schema
  defp resource("api_definitions"), do: ApiDefinition
  defp resource("specs"), do: Spec
  defp resource("people"), do: Person

  defp read_fields(resource, fields, tenant_id, actor) do
    resource |> Ash.Query.select(fields) |> Ash.read(actor: actor, tenant: tenant_id)
  end

  defp tenant(tenant_id, actor), do: Ash.get(Tenant, tenant_id, actor: actor)

  defp invalid(message), do: {:error, {:invalid, message}}

  # ---- One record ----------------------------------------------------------------

  @doc """
  The export of the `kind` record `ref` names (an id or a name):
  `{:ok, {:yaml, name, text}}` for a pipeline, test, recipe, schema, API
  definition or spec, one document an import reads on its own, and
  `{:ok, {:zip, name, archive}}` for a request, system or person, whose
  tasks, conversation and documents are files beside it. A pipeline the
  record calls or links to is not in it: `resolve/3` with `export/3` brings
  those.
  """
  @spec record(String.t(), term(), String.t(), String.t()) ::
          {:ok, {:yaml | :zip, String.t(), binary()}} | {:error, refusal() | term()}
  def record(tenant_id, actor, kind, ref) when kind in @kinds do
    with {:ok, rows} <- rows(kind, tenant_id, actor),
         {:ok, row} <- RecordRef.pick(rows, ref, @words[kind]) do
      document(kind, to_string(row.id), to_string(row.name), tenant_id, actor)
    end
  end

  defp document(kind, id, name, tenant_id, actor) when kind in ~w(requests systems people) do
    with {:ok, zip} <- export(tenant_id, actor, %{kind => [id]}), do: {:ok, {:zip, name, zip}}
  end

  defp document("recipes", id, name, tenant_id, _actor) do
    with {:ok, [recipe]} <- recipes(tenant_id, [id]) do
      case Exporter.export_recipe(recipe) do
        {:ok, doc} ->
          yaml(name, doc)

        :skip ->
          invalid("The recipe holds a masked value and cannot be exported")
      end
    end
  end

  defp document("specs", id, name, tenant_id, _actor) do
    with {:ok, %{specs: [spec]}} <- SpecRecords.export(tenant_id, only: [id]),
         do: yaml(name, SpecRecords.document(spec))
  end

  defp document(kind, id, name, tenant_id, actor) do
    with {:ok, record} <- Ash.get(resource(kind), id, actor: actor, tenant: tenant_id),
         do: yaml(name, record_doc(kind, record, tenant_id, actor))
  end

  defp yaml(name, doc), do: {:ok, {:yaml, name, Exporter.to_yaml(doc)}}

  # Masked for an actor who may not see this tenant's recorded data
  # unmasked (`MaskingAccess`); a pipeline's tests hold recorded values too.
  defp record_doc("tests", test, tenant_id, actor) do
    scope = MaskingAccess.scope(actor, tenant_id)
    test |> mask_test(scope) |> Exporter.export_test(scope: scope)
  end

  defp record_doc("pipelines", pipeline, tenant_id, actor) do
    scope = MaskingAccess.scope(actor, tenant_id)
    exported = Exporter.export_pipeline(pipeline, nil, nil, scope: scope, triggers: :read)

    exported
    |> Exporter.with_requires(Exporter.with_triggers([pipeline], [exported]), tenant_id)
    |> StepFiles.put_files([pipeline], tenant_id)
  end

  defp record_doc("schemas", schema, _tenant_id, _actor), do: Exporter.export_schema(schema)

  defp record_doc("api_definitions", definition, tenant_id, actor) do
    [doc] =
      Archive.api_definition_documents(
        [definition],
        tenant_id,
        reads_clients?(actor, tenant_id)
      )

    doc
  end

  defp mask_test(test, :unmasked), do: test
  defp mask_test(test, scope), do: TestMasking.mask(test, scope)

  # ---- The archive ---------------------------------------------------------------

  @doc """
  The ZIP archive of `picks`. A task, message or document on a record that
  is not picked is not in it, and nothing is added to the picks: a pipeline
  they call is there when `resolve/3` or the Export page put it there.
  """
  @spec export(String.t(), term(), picks()) :: {:ok, binary()} | {:error, refusal() | term()}
  def export(tenant_id, actor, picks) do
    ids = fn kind -> Map.get(picks, kind, []) end
    groups = Enum.filter(ids.("groups"), &(&1 in @groups))

    with {:ok, tenant} <- tenant(tenant_id, actor),
         {:ok, pipelines} <- read_ids(Pipeline, ids.("pipelines"), actor, tenant_id),
         {:ok, tests} <- read_ids(TestResource, ids.("tests"), actor, tenant_id),
         {:ok, recipes} <- recipes(tenant_id, ids.("recipes")),
         {:ok, schemas} <- read_ids(Schema, ids.("schemas"), actor, tenant_id),
         {:ok, definitions} <-
           read_ids(ApiDefinition, ids.("api_definitions"), actor, tenant_id),
         {:ok, requests} <-
           read_ids(Ash.Query.select(Intake, [:id]), ids.("requests"), actor, tenant_id),
         {:ok, systems} <-
           ExternalSystem
           |> Ash.Query.select([:id, :key])
           |> read_ids(ids.("systems"), actor, tenant_id),
         {:ok, people} <-
           read_ids(Ash.Query.select(Person, [:id, :name]), ids.("people"), actor, tenant_id),
         {:ok, specs} <- read_ids(Ash.Query.select(Spec, [:id]), ids.("specs"), actor, tenant_id),
         {:ok, resources} <- resources(tenant_id, groups, systems, people, actor),
         {:ok, records} <- resource_records(tenant_id, groups),
         {:ok, intake_records} <- requests(tenant_id, groups, requests),
         {:ok, conversations} <- conversations(tenant_id, requests, systems, people, groups),
         {:ok, alerts} <- alerts(tenant_id, groups),
         {:ok, spec_records} <- specs(tenant_id, specs) do
      sections = ids.("settings")

      Archive.create_archive(tests, pipelines, tenant,
        scope: MaskingAccess.scope(actor, tenant_id),
        recipes: recipes,
        schemas: schemas,
        api_definitions: definitions,
        clients: reads_clients?(actor, tenant_id),
        include_settings: sections != [],
        settings_sections: sections,
        variable_values: Map.get(picks, "variable_values", true),
        tenant_resources: resources,
        resource_records: records,
        intake_records:
          intake_records
          |> Map.merge(conversations)
          |> Map.merge(alerts)
          |> Map.merge(spec_records)
      )
    end
  end

  # The picked groups of `TenantResources`, with the picked systems (by
  # key) and people (by name, each unique in a tenant). The export reads
  # without policies, so the clients go in only for an actor who may read
  # them, and the systems and people are the ones read as the actor.
  defp resources(tenant_id, groups, systems, people, actor) do
    picked = for name <- groups, group = @resource_groups[name], do: group

    if picked == [] and systems == [] and people == [] do
      {:ok, %{}}
    else
      clients = :clients in picked and reads_clients?(actor, tenant_id)
      keys = MapSet.new(systems, & &1.key)
      names = MapSet.new(people, & &1.name)

      with {:ok, resources} <-
             TenantResources.export(tenant_id,
               clients: clients,
               trusted_issuers: reads_trusted_issuers?(actor, tenant_id)
             ) do
        {:ok,
         resources
         |> Map.take(picked)
         |> Map.put(:systems, Enum.filter(resources.systems, &(&1["key"] in keys)))
         |> Map.put(:people, Enum.filter(resources.people, &(&1["name"] in names)))}
      end
    end
  end

  defp resource_records(tenant_id, groups) do
    if "resources" in groups, do: ResourceRecords.export(tenant_id), else: {:ok, []}
  end

  # The picked requests, and their request types: every type when the
  # group is picked, else the types of the picked requests, since the
  # import refuses a request whose type the target lacks.
  defp requests(tenant_id, groups, requests) do
    all_types? = "request_types" in groups

    if requests == [] and not all_types? do
      {:ok, %{}}
    else
      only = Enum.map(requests, & &1.id)

      with {:ok, records} <- IntakeRecords.export(tenant_id, requests: true, only: only),
           do: {:ok, if(all_types?, do: records, else: used_types(records))}
    end
  end

  defp used_types(records) do
    used = MapSet.new(records.requests, & &1["type"])
    Map.update!(records, :request_types, &Enum.filter(&1, fn type -> type["key"] in used end))
  end

  # What belongs to the picked requests, systems and people: their
  # conversations and documents, and the tasks of the requests and of the
  # systems themselves. The tasks on neither are the group `other_tasks`.
  defp conversations(tenant_id, requests, systems, people, groups) do
    other? = "other_tasks" in groups

    if requests == [] and systems == [] and people == [] and not other? do
      {:ok, %{}}
    else
      ids = fn records -> Enum.map(records, & &1.id) end

      only = %{
        requests: ids.(requests),
        systems: ids.(systems),
        people: ids.(people),
        other: other?
      }

      with {:ok, conversations} <- ConversationRecords.export(tenant_id, only: only),
           {:ok, tasks} <- WorkRecords.export(tenant_id, only: only),
           do: {:ok, Map.merge(conversations, tasks)}
    end
  end

  # The alerts with their Solved before entries, and the rules' settings,
  # each only when picked.
  defp alerts(tenant_id, groups) do
    alerts? = "alerts" in groups
    rules? = "alert_rules" in groups

    if alerts? or rules? do
      with {:ok, records} <- AlertRecords.export(tenant_id, alerts: alerts?),
           do: {:ok, if(rules?, do: records, else: Map.delete(records, :alert_rules))}
    else
      {:ok, %{}}
    end
  end

  defp specs(_tenant_id, []), do: {:ok, %{}}
  defp specs(tenant_id, specs), do: SpecRecords.export(tenant_id, only: Enum.map(specs, & &1.id))

  defp recipes(_tenant_id, []), do: {:ok, []}

  defp recipes(tenant_id, ids) do
    with {:ok, recipes} <- Recipes.list(tenant_id),
         do: {:ok, Enum.filter(recipes, &(to_string(&1.id) in ids))}
  end

  defp read_ids(_resource, [], _actor, _tenant_id), do: {:ok, []}

  defp read_ids(resource, ids, actor, tenant_id) do
    # A text that is no UUID names no record.
    valid = Enum.filter(ids, &match?({:ok, _uuid}, Ecto.UUID.cast(&1)))

    resource
    |> Ash.Query.filter(id in ^valid)
    |> Ash.read(actor: actor, tenant: tenant_id)
  end
end
