defmodule Alternera.Pipelines.ReleaseApi do
  @moduledoc """
  Pipeline releases over the JSON:API and MCP. `PipelineRelease`'s generic
  actions and `Mcp.PipelinesTools` call this module, so the routes and the
  tools answer the same, and it calls `Pipelines.Releases` as the Releases tab
  does.

  Every function takes the action's arguments and its context (`:actor`,
  `:tenant`) and answers `{:ok, map}` or `{:error, exception}`, an exception
  the JSON:API renders.

    * **Roles.** As the tab: reading is for members of the tenant, every
      write for a tenant admin or a developer, and an API key needs one of
      those roles too (the actions' policies, then the resources' through
      the actor). Switching release control is a tenant setting and takes
      a tenant admin.
    * **Release control.** Activating in the default environment needs it
      on, as the tab offers it only then: without it a save is live already.
      Activating in a named environment (`environment_id`) does not. `set_control/2` switches it, as the
      tab's switch does, so a tenant built by a script can end released;
      turning it on releases what is served first, so traffic does not
      change.
    * **Masking.** `export/2` holds recorded values, shown under the caller's
      `MaskingAccess.scope/2`.
  """

  require Ash.Query
  require Logger

  alias Alternera.Accounts.Tenant
  alias Alternera.Licensing.FeatureNotLicensed
  alias Alternera.MaskingAccess
  alias Alternera.Pipelines.ApiDefinitions.ApiVersions
  alias Alternera.Pipelines.EnvironmentReleases
  alias Alternera.Pipelines.Hooks
  alias Alternera.Pipelines.PipelineRelease
  alias Alternera.Pipelines.Releases
  alias Alternera.Pipelines.Triggers.Transfer
  alias Alternera.Pipelines.VariableManifest
  alias Ash.Error.Changes.InvalidArgument

  @type result :: {:ok, map()} | {:error, term()}

  @doc "The tenant's releases, newest first, each with its state."
  @spec list(map(), map()) :: result()
  def list(_args, context) do
    with {:ok, releases} <- Releases.list(context.tenant, context.actor) do
      current = current_id(releases)
      names = api_names(context.tenant)
      views = Enum.map(releases, &view(&1, current, names))
      {:ok, %{releases: views, count: length(views)}}
    end
  end

  @doc """
  One release, with `variables`: each tenant variable its pipelines
  reference against the tenant now (`status` present, differs, missing or
  wrong_kind; a plain one with the value its file suggested and the value
  here), and `may_read_other_variables`, the steps that may read variables
  by a name nothing shows.
  """
  @spec get(map(), map()) :: result()
  def get(%{id: id}, context) do
    with {:ok, %{releases: releases}} <- list(%{}, context),
         {:ok, release} <- Releases.get(context.tenant, id, context.actor),
         {:ok, items, unseen} <- Releases.variable_check(release) do
      shown =
        Enum.find(releases, &(&1.id == id)) || view(release, nil, api_names(context.tenant))

      {:ok,
       Map.merge(shown, %{
         variables: Enum.map(items, &variable_view/1),
         may_read_other_variables: unseen
       })}
    end
  end

  defp variable_view(item) do
    %{
      name: item.name,
      kind: item.kind,
      status: item.status,
      suggested_value: item.suggestion,
      value_here: item.current,
      used_in: item.used_in
    }
  end

  @doc """
  A ready release of `pipeline_ids` at their current revisions (every pipeline
  without it), with their tests frozen. Nothing live changes.
  """
  @spec create(map(), map()) :: result()
  def create(args, context) do
    opts = args |> Map.take([:pipeline_ids, :version, :name, :note]) |> Map.to_list()

    with {:ok, release} <- Releases.create(context.tenant, context.actor, opts) do
      {:ok, view(release, nil, api_names(release.tenant_id))}
    end
  end

  @doc """
  Makes a ready release live, over what is live now. Refused while a tenant
  variable its pipelines reference is missing or of the other kind; the
  refusal names them (create them through the variables API, then try
  again), and `get/2` lists them as `variables`. Refused too while a trigger
  it holds has the name of one here of the other kind, naming each.
  """
  @spec activate(map(), map()) :: result()
  def activate(%{id: id, environment_id: environment_id}, context)
      when is_binary(environment_id) do
    with {:ok, tenant} <- tenant(context) do
      case EnvironmentReleases.activate(tenant.id, id, environment_id, context.actor) do
        {:ok, activation} -> {:ok, environment_view(activation, context)}
        {:error, reason} -> {:error, refusal(reason)}
      end
    end
  end

  def activate(%{id: id}, context) do
    with {:ok, tenant} <- controlled_tenant(context) do
      case Releases.activate(tenant, id, context.actor) do
        {:ok, release} -> {:ok, view(release, release.id, api_names(release.tenant_id))}
        {:error, reason} -> {:error, refusal(reason)}
      end
    end
  end

  # The release as it is after going live in the environment, read again;
  # it went live whatever this read does, so a failed one (logged by
  # `Releases.get/3`) answers the activation alone, under the release's id.
  defp environment_view(activation, context) do
    environment = %{
      environment_id: activation.environment_id,
      environment_items: activation.items,
      environment_activated_at: activation.activated_at
    }

    case Releases.get(activation.tenant_id, activation.release_id, context.actor) do
      {:ok, release} ->
        release |> view(nil, api_names(activation.tenant_id)) |> Map.merge(environment)

      {:error, _logged} ->
        Map.put(environment, :id, activation.release_id)
    end
  end

  @doc """
  Makes a release live in the next environment in the tenant's order
  (`EnvironmentReleases.promote/3`), answering the release with
  `environment`, where it went (`id` nil for the default environment).
  """
  @spec promote(map(), map()) :: result()
  def promote(%{id: id}, context) do
    with {:ok, tenant} <- tenant(context) do
      case EnvironmentReleases.promote(tenant, id, context.actor) do
        {:ok, target} -> {:ok, with_environment(id, target, context)}
        {:error, reason} -> {:error, refusal(reason)}
      end
    end
  end

  @doc """
  Goes back to a release: in environment `environment_id`
  (`EnvironmentReleases.roll_back/4`), or, without one, in the default
  environment (`Releases.roll_back/4`, a new release with its set, which
  needs release control).
  """
  @spec roll_back(map(), map()) :: result()
  def roll_back(%{id: id, environment_id: environment_id}, context)
      when is_binary(environment_id) do
    with {:ok, tenant} <- tenant(context) do
      case EnvironmentReleases.roll_back(tenant.id, id, environment_id, context.actor) do
        {:ok, activation} -> {:ok, environment_view(activation, context)}
        {:error, reason} -> {:error, refusal(reason)}
      end
    end
  end

  def roll_back(%{id: id}, context) do
    with {:ok, tenant} <- controlled_tenant(context) do
      case Releases.roll_back(tenant.id, id, context.actor) do
        {:ok, release} -> {:ok, view(release, release.id, api_names(release.tenant_id))}
        {:error, reason} -> {:error, refusal(reason)}
      end
    end
  end

  @doc """
  What each environment runs (`EnvironmentReleases.overview/1`): in the
  tenant's order, the default one (`id` nil, "Live") last; each with its
  `source`, the release it serves, whether it still `follows_default`,
  `pipelines`, pipeline id => revision, and `compile`: how a named
  environment runs its own release (`state` nil before any compile,
  `compiling`, `compiled` with its `version`, or `failed` with its `error`),
  nil for the others.
  """
  @spec environments(map(), map()) :: result()
  def environments(_args, context) do
    case EnvironmentReleases.overview(context.tenant) do
      {:ok, columns} ->
        {:ok, %{environments: Enum.map(columns, &column_view/1)}}

      :error ->
        {:error, "the environments could not be read"}
    end
  end

  defp column_view(column) do
    %{
      id: environment_id(column),
      name: column.name,
      color: column.color,
      source: column.source,
      release: column.release && release_ref(column.release),
      follows_default: column.follows_default,
      activated_at: column.activated_at,
      pipelines: column.items,
      compile: column.compile
    }
  end

  defp environment_id(%{key: :default}), do: nil
  defp environment_id(%{key: id}), do: id

  defp release_ref(release),
    do: %{id: release.id, number: release.number, version: release.version, name: release.name}

  defp with_environment(id, target, context) do
    environment = %{environment: %{id: environment_id(target), name: target.name}}

    case list(%{}, context) do
      {:ok, %{releases: releases}} ->
        releases
        |> Enum.find(%{id: id}, &(&1.id == id))
        |> Map.merge(environment)

      {:error, _logged} ->
        Map.put(environment, :id, id)
    end
  end

  # A refusal the caller can act on, as an argument error; anything else
  # as it came.
  defp refusal({:missing_variables, missing}),
    do:
      InvalidArgument.exception(
        field: :variables,
        message: "the release #{VariableManifest.missing_text(missing)}"
      )

  defp refusal({:trigger_kinds, clashes}),
    do:
      InvalidArgument.exception(
        field: :triggers,
        message: "the release cannot write its triggers: #{Transfer.clash_text(clashes)}"
      )

  defp refusal({:goes_live, text}),
    do: InvalidArgument.exception(field: :id, message: text)

  defp refusal(:not_releases),
    do:
      InvalidArgument.exception(
        field: :environment_id,
        message: "the environment follows saves; it takes no release"
      )

  # As every licence gate answers: 403 `feature_not_licensed`.
  defp refusal(:not_licensed), do: FeatureNotLicensed.exception(feature: :environments)

  defp refusal(:environment_not_found),
    do:
      InvalidArgument.exception(
        field: :environment_id,
        message: "no such environment in the tenant"
      )

  defp refusal(:no_next_environment),
    do:
      InvalidArgument.exception(
        field: :id,
        message: "the release is live in the last environment already"
      )

  defp refusal(:release_control_off),
    do:
      InvalidArgument.exception(
        field: :release_control,
        message:
          "the next environment is the default one, which needs release control, turned on " <>
            "on the Releases tab or with set_pipeline_release_control"
      )

  defp refusal(:never_active_here),
    do:
      InvalidArgument.exception(
        field: :environment_id,
        message: "the release was never live in that environment"
      )

  defp refusal(other), do: other

  @doc "Deletes a ready release."
  @spec discard(map(), map()) :: result()
  def discard(%{id: id}, context) do
    with {:ok, tenant} <- tenant(context),
         :ok <- Releases.discard(tenant, id, context.actor) do
      {:ok, %{id: id, deleted: true}}
    end
  end

  @doc """
  The release's file, masked for the caller, which an import lands as a
  ready release. `layout: :directory` answers the release as a directory
  (`ExportImport.ReleaseDirectory`): `files`, each a path, its content and
  its encoding, in place of `yaml`. `include_files: false` leaves out the
  bytes of the uploaded files its steps pin (WebAssembly modules) and
  names them by digest in `files_left_out`: an import then needs the
  tenant to store them already.
  """
  @spec export(map(), map()) :: result()
  def export(%{id: id} = args, context) do
    scope = MaskingAccess.scope(context.actor, context.tenant)
    include_files? = Map.get(args, :include_files, true) != false

    with {:ok, release} <- Releases.get(context.tenant, id, context.actor),
         {:ok, exported} <- export_layout(Map.get(args, :layout), release, scope, include_files?) do
      {:ok, Map.merge(%{id: id, masked: scope != :unmasked}, exported)}
    end
  end

  defp export_layout(:directory, release, scope, include_files?) do
    with {:ok, %{files: files, files_left_out: left_out}} <-
           Hooks.export_release_files(release, scope, include_files?) do
      {:ok, %{files: Enum.map(files, &file_view/1), files_left_out: left_out}}
    end
  end

  defp export_layout(_file, release, scope, include_files?),
    do: Hooks.export_release_yaml(release, scope, include_files?)

  # A file of the directory as JSON carries it: text as it is, a step
  # file's bytes in base64.
  defp file_view({path, bytes}) do
    if String.valid?(bytes) and not String.starts_with?(path, "files/"),
      do: %{path: path, content: bytes, encoding: "utf8"},
      else: %{path: path, content: Base.encode64(bytes), encoding: "base64"}
  end

  @doc """
  Switches release control (`Releases.turn_on/2`, `turn_off/2`) when
  `release_control` is given and differs from now. Answers the switch as
  it is after, and `release`, the active release, while it is on.
  """
  @spec set_control(map(), map()) :: result()
  def set_control(args, context) do
    with {:ok, tenant} <- tenant(context),
         {:ok, tenant} <- switch(tenant, Map.get(args, :release_control), context),
         {:ok, active} <- active_release(tenant, context) do
      {:ok, %{release_control: tenant.release_control, release: active}}
    end
  end

  defp switch(tenant, nil, _context), do: {:ok, tenant}
  defp switch(%{release_control: same} = tenant, same, _context), do: {:ok, tenant}
  defp switch(tenant, true, context), do: Releases.turn_on(tenant, context.actor)
  defp switch(tenant, false, context), do: Releases.turn_off(tenant, context.actor)

  # The release activated last, as `list/2` and the Releases tab call the
  # active one, read alone. By `activated_at`, not `number`: a ready
  # release activated after a newer one is the live one.
  defp active_release(%{release_control: false}, _context), do: {:ok, nil}

  defp active_release(tenant, context) do
    PipelineRelease
    |> Ash.Query.filter(not is_nil(activated_at))
    |> Ash.Query.sort(activated_at: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read_one(actor: context.actor, tenant: tenant.id)
    |> case do
      {:ok, nil} ->
        {:ok, nil}

      {:ok, release} ->
        {:ok, view(release, release.id, api_names(release.tenant_id))}

      {:error, error} = failed ->
        Logger.error(
          "Could not read the active release of tenant #{tenant.id}: #{inspect(error)}"
        )

        failed
    end
  end

  defp tenant(context), do: Ash.get(Tenant, context.tenant, actor: context.actor)

  defp controlled_tenant(context) do
    case tenant(context) do
      {:ok, %{release_control: true} = tenant} ->
        {:ok, tenant}

      {:ok, _not_controlled} ->
        {:error,
         InvalidArgument.exception(
           field: :release_control,
           message:
             "needs release control, turned on on the Releases tab " <>
               "or with set_pipeline_release_control"
         )}

      {:error, _unread} = failed ->
        failed
    end
  end

  # The active release is the newest one activated, as the Releases tab says.
  # The release activated last, as the Releases tab reads it: the highest
  # number activated is not it once an older ready release is activated.
  defp current_id(releases) do
    releases
    |> Enum.filter(& &1.activated_at)
    |> Enum.max_by(& &1.activated_at, DateTime, fn -> nil end)
    |> case do
      nil -> nil
      release -> release.id
    end
  end

  # The definitions' names, to name a release's API versions by; a failed
  # read (logged) names them by id.
  defp api_names(tenant_id) do
    case ApiVersions.names(tenant_id) do
      {:ok, names} -> names
      :error -> %{}
    end
  end

  defp view(release, current, names) do
    %{
      id: release.id,
      number: release.number,
      version: release.version,
      name: release.name,
      note: release.note,
      state: state(release, current),
      selection: release.selection,
      items: release.items,
      api_versions: ApiVersions.named(release.api_versions, names),
      activated_at: release.activated_at,
      imported_from: release.imported_from,
      created_by_id: release.created_by_id,
      released_by_id: release.released_by_id,
      inserted_at: release.inserted_at
    }
  end

  defp state(%{activated_at: nil}, _current), do: "ready"
  defp state(%{id: current}, current), do: "active"
  defp state(_release, _current), do: "earlier"
end
