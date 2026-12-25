defmodule Alternera.Pipelines.ApiDefinitions.ApiVersions do
  @moduledoc """
  Which version of each API definition a step that names one, and no
  version of its own, reads. Three words, used the same way everywhere:

    * **Draft**: the definition as stored. Traffic in an environment that
      follows saves and pipeline tests read it, so a version being built can be tried before it is
      released.
    * **Active**: one exact release of the definition, chosen on it
      (`ApiDefinition.active_version`, "Make active"). The next pipeline
      release takes it.
    * **Live**: what live traffic reads. Under release control the version
      the active pipeline release recorded (`PipelineRelease.api_versions`),
      so making a version active changes nothing live until a pipeline
      release takes it, and a rollback goes back to what the older release
      recorded. Without release control the Active version, at once.

  A definition with no Active version, or one a pipeline release did not
  record (release control turned on before it had one), reads what it read
  before versions were recorded: the Draft without release control, the
  revision the active release pinned (`ApiDefinitions.pinned/1`) under it.
  A pipeline release is refused while a pipeline it holds names a
  definition with no Active version (`ApiDefinitions.DraftLinks`), so that
  happens only to a release made live at once (turning release control on,
  a rollback).

  Traffic in a named environment that serves releases reads the versions
  recorded when its release was made live there
  (`PipelineReleaseActivation.api_versions`), so what is tried there is
  what Activate serves.
  """

  require Ash.Query
  require Logger

  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Pipelines.ApiDefinitionRelease
  alias Alternera.Pipelines.ApiDefinitions.Versions
  alias Alternera.Pipelines.PipelineRelease
  alias Alternera.Pipelines.ReadFailures
  alias Alternera.Pipelines.Releases
  alias Alternera.SystemActor

  @typedoc "API definition id => an exact release version (`3.0.1`)."
  @type versions :: %{String.t() => String.t()}

  @doc """
  The Active version of every definition of `tenant_id` that has one:
  `{:ok, versions}` or `:error` (logged).
  """
  @spec active(String.t()) :: {:ok, versions()} | :error
  def active(tenant_id) do
    ApiDefinition
    |> Ash.Query.filter(tenant_id == ^tenant_id and not is_nil(active_version))
    |> Ash.Query.select([:id, :active_version])
    |> Ash.read(actor: SystemActor.new(), tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, definitions} ->
        {:ok, Map.new(definitions, &{&1.id, &1.active_version})}

      {:error, error} ->
        ReadFailures.note("the Active API versions", error)

        Logger.error(
          "Failed to read the Active API versions of tenant #{tenant_id}: #{inspect(error)}"
        )

        :error
    end
  end

  @doc """
  What live traffic of `tenant_id` reads for a step with no version of its
  own: `{:ok, versions}` (the active pipeline release's recorded versions
  under release control, the Active ones without), `{:ok, nil}` under
  release control with no active release or one that recorded none, or
  `:error` (logged).
  """
  @spec live(String.t()) :: {:ok, versions() | nil} | :error
  def live(tenant_id) do
    if Releases.control?(tenant_id), do: active_release(tenant_id), else: active(tenant_id)
  end

  defp active_release(tenant_id) do
    PipelineRelease
    |> Ash.Query.filter(tenant_id == ^tenant_id and not is_nil(activated_at))
    |> Ash.Query.sort(activated_at: :desc)
    |> Ash.Query.limit(1)
    |> Ash.Query.select([:api_versions])
    |> Ash.read_one(actor: SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, nil} ->
        {:ok, nil}

      {:ok, %PipelineRelease{api_versions: versions}} ->
        {:ok, versions}

      {:error, error} ->
        ReadFailures.note("the API versions", error)

        Logger.error(
          "Failed to read the API versions of tenant #{tenant_id}'s active release: " <>
            inspect(error)
        )

        :error
    end
  end

  @typedoc """
  One API definition's versions as the APIs tab, the step editors and the
  release dialog show them: `active` its Active version, `live` the
  version live traffic reads (nil when it reads no release: no Active
  version, or none recorded), `draft_changed` whether the Draft holds
  changes its Active version does not (nil without an Active version or
  when it cannot be told, logged).
  """
  @type row :: %{
          id: String.t(),
          name: String.t(),
          active: String.t() | nil,
          live: String.t() | nil,
          draft_changed: boolean() | nil
        }

  @doc """
  Every definition of `tenant_id` with its versions (`row()`), by name:
  `{:ok, rows}` or `:error` (logged). The tenant-wide reads
  `draft_changed` needs, and the Active releases, are read once for all
  the definitions.
  """
  @spec overview(String.t()) :: {:ok, [row()]} | :error
  def overview(tenant_id) do
    with {:ok, definitions} <- definitions(tenant_id),
         {:ok, live} <- live(tenant_id) do
      changed = drafts_changed(tenant_id, definitions)

      {:ok,
       definitions
       |> Enum.sort_by(& &1.name)
       |> Enum.map(fn definition ->
         %{
           id: definition.id,
           name: definition.name,
           active: definition.active_version,
           live: Map.get(live || %{}, definition.id),
           draft_changed: Map.get(changed, definition.id)
         }
       end)}
    end
  end

  @doc """
  `versions` (definition id => version) as `[%{api_definition: name,
  version: version}]` by name; a definition deleted since is named by its
  id. `names` is `%{id => name}`.
  """
  @spec named(versions() | nil, %{String.t() => String.t()}) :: [map()]
  def named(nil, _names), do: []

  def named(versions, names) do
    versions
    |> Enum.map(fn {id, version} ->
      %{api_definition: Map.get(names, id, id), version: version}
    end)
    |> Enum.sort_by(& &1.api_definition)
  end

  @doc "The tenant's definitions' names by id: `{:ok, map}` or `:error` (logged)."
  @spec names(String.t()) :: {:ok, %{String.t() => String.t()}} | :error
  def names(tenant_id) do
    ApiDefinition
    |> Ash.Query.filter(tenant_id == ^tenant_id)
    |> Ash.Query.select([:id, :name])
    |> Ash.read(actor: SystemActor.new(), tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, definitions} ->
        {:ok, Map.new(definitions, &{&1.id, &1.name})}

      {:error, error} ->
        ReadFailures.note("the API definition names", error)

        Logger.error(
          "Failed to read the API definition names of tenant #{tenant_id}: #{inspect(error)}"
        )

        :error
    end
  end

  defp definitions(tenant_id) do
    case ApiDefinition.list_for_tenant(tenant_id, actor: SystemActor.new(), tenant: tenant_id) do
      {:ok, definitions} ->
        {:ok, definitions}

      {:error, error} ->
        ReadFailures.note("the API definitions", error)

        Logger.error(
          "Failed to list the API definitions of tenant #{tenant_id}: #{inspect(error)}"
        )

        :error
    end
  end

  # Whether the Draft of each definition with an Active version holds
  # changes that version does not (`Versions.changes_since/2`), by id;
  # one that cannot be told (logged) is left out, nil.
  defp drafts_changed(tenant_id, definitions) do
    active = Enum.filter(definitions, &is_binary(&1.active_version))

    with [_ | _] <- active,
         {:ok, shared} <- Versions.shared(tenant_id),
         {:ok, releases} <- active_releases(tenant_id, active, shared.index) do
      # A generator of one, not a binding: a binding among the filters
      # would drop `false` (the draft is the same) as well as nil.
      for definition <- active,
          changed <- [
            draft_changed(tenant_id, definition, Map.get(releases, definition.id), shared)
          ],
          changed != nil,
          into: %{},
          do: {definition.id, changed}
    else
      [] ->
        %{}

      {:error, message} ->
        Logger.warning(
          "Could not tell whether the drafts of tenant #{tenant_id}'s API definitions " <>
            "changed since their Active versions: #{message}"
        )

        %{}
    end
  end

  # The release of each definition's Active version, by definition id, in
  # one read.
  defp active_releases(tenant_id, definitions, entries) do
    wanted = MapSet.new(definitions, &{&1.id, &1.active_version})

    ids =
      for entry <- entries,
          MapSet.member?(wanted, {entry.api_definition_id, entry.version}),
          do: entry.id

    ApiDefinitionRelease
    |> Ash.Query.filter(id in ^ids)
    |> Ash.read(actor: SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, releases} ->
        {:ok, Map.new(releases, &{&1.api_definition_id, &1})}

      {:error, error} ->
        ReadFailures.note("the Active API releases", error)

        Logger.error(
          "Failed to read the Active API releases of tenant #{tenant_id}: #{inspect(error)}"
        )

        {:error, "the Active releases could not be read"}
    end
  end

  defp draft_changed(tenant_id, definition, nil, _shared) do
    Logger.warning(
      "API definition #{definition.name} of tenant #{tenant_id} has no release " <>
        "#{definition.active_version}, its Active version"
    )

    nil
  end

  defp draft_changed(tenant_id, definition, release, shared) do
    case Versions.contents(tenant_id, definition, shared) do
      {:ok, attrs} ->
        Versions.changes_since(release, attrs) != []

      {:error, message} ->
        Logger.warning(
          "Could not tell whether the draft of API definition #{definition.name} of tenant " <>
            "#{tenant_id} changed since #{definition.active_version}: #{message}"
        )

        nil
    end
  end
end
