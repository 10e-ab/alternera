defmodule AlterneraProxy.Pipelines.ApiDefinitions.DraftLinks do
  @moduledoc """
  The links of a pipeline to something unreleased, which a pipeline
  release refuses (`Changes.ApplyRelease`, `Changes.EditSelection`) when
  the tenant requires released API definitions (`enforce/2`): a released
  pipeline then reads only released contracts. Otherwise the release pins
  what they read at its stored revision.

    * a step that names an API definition with no version, or `draft`
      (`ApiDefinitions.StepSettings.draft_links/1`);
    * a registry reference with no version, or `@draft`, in a step's
      schema field (`SchemaRegistry.schema_fields/1`) or a `json`
      parameter's schema (`Declarations.schema_of/1`).
  """

  require Logger

  alias AlterneraProxy.Pipelines.ApiDefinitions.StepSettings
  alias AlterneraProxy.Pipelines.Declarations
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Revisions
  alias AlterneraProxy.Pipelines.SchemaRegistry
  alias AlterneraProxy.Pipelines.SchemaRegistry.Closure
  alias AlterneraProxy.Pipelines.SchemaRegistry.UsedBy
  alias AlterneraProxy.Pipelines.Semver
  alias AlterneraProxy.Repo
  alias Ecto.Adapters.SQL

  @shown 8

  @doc """
  Checks `set` (pipeline id => revision) of `tenant_id`, each pipeline read
  at its revision: `:ok`, or `{:error, {:draft_links, messages}}`, each
  message naming the pipeline. A revision that cannot be read is left to
  the release's own check (`Revisions.pin/2`).
  """
  @spec check(String.t(), %{String.t() => pos_integer()}) ::
          :ok | {:error, {:draft_links, [String.t()]}}
  def check(tenant_id, set) do
    messages = tenant_id |> by_pipeline(set) |> Enum.sort() |> Enum.flat_map(&elem(&1, 1))
    if messages == [], do: :ok, else: {:error, {:draft_links, messages}}
  end

  @doc """
  The messages of `check/2` by pipeline id, for the pipelines of `set`
  that have any; each message names its pipeline.
  """
  @spec by_pipeline(String.t(), %{String.t() => pos_integer()}) :: %{
          String.t() => [String.t()]
        }
  def by_pipeline(tenant_id, set) do
    set
    |> Enum.flat_map(fn {id, revision} ->
      case Revisions.fetch_whole(tenant_id, id, revision) do
        {:ok, pipeline, _saved_at} ->
          case of(pipeline) do
            [] -> []
            messages -> [{id, for(message <- messages, do: "#{pipeline.name}: #{message}")}]
          end

        {:error, error} ->
          Logger.warning(
            "Pipeline #{id} revision #{revision} of tenant #{tenant_id} could not be read " <>
              "for its draft links: #{inspect(error)}"
          )

          []
      end
    end)
    |> Map.new()
  end

  @doc """
  `check/2` when the tenant requires released API definitions
  (`release_requires_released_apis`), else `:ok`: a release then pins each
  definition and schema at its stored revision. The setting is read from
  the row, not the settings cache, so a release made just after the switch
  sees it; `{:error, reason}` when it cannot be read.
  """
  @spec enforce(String.t(), %{String.t() => pos_integer()}) ::
          :ok | {:error, {:draft_links, [String.t()]}} | {:error, term()}
  def enforce(tenant_id, set) do
    case required?(tenant_id) do
      {:ok, true} -> check(tenant_id, set)
      {:ok, false} -> :ok
      {:error, error} -> {:error, error}
    end
  end

  defp required?(tenant_id) do
    case SQL.query(
           Repo,
           "SELECT release_requires_released_apis FROM tenants WHERE id = $1",
           [Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: [[required]]}} ->
        {:ok, required == true}

      {:ok, %{rows: []}} ->
        {:error, :tenant_not_found}

      {:error, error} ->
        Logger.error(
          "Could not read whether tenant #{tenant_id} requires released API definitions: " <>
            inspect(error)
        )

        {:error, error}
    end
  end

  @doc "The refusal `check/2`'s messages make, as one sentence and a list."
  @spec message([String.t()]) :: String.t()
  def message(messages) do
    {shown, rest} = Enum.split(messages, @shown)
    more = if rest == [], do: "", else: "; and #{length(rest)} more"

    "a release reads released API definitions and schemas only; give these a version " <>
      "range: " <> Enum.join(shown, "; ") <> more
  end

  @doc "What of `pipeline` reads a draft, as messages."
  @spec of(map()) :: [String.t()]
  def of(pipeline) do
    lists = Flow.sections(pipeline)

    definitions = for {_section, message} <- StepSettings.draft_links(lists), do: message

    steps =
      for {entry, module, settings} <- UsedBy.schema_steps(lists),
          name <- SchemaRegistry.settings_references(module, settings),
          draft?(name),
          do: "step #{entry.label}: registry:#{name} has no version (it reads the draft)"

    parameters =
      for parameter <- List.wrap(Map.get(pipeline, :parameters)),
          is_map(parameter),
          schema = Declarations.schema_of(parameter),
          schema != nil,
          name <- Closure.references(schema),
          draft?(name),
          uniq: true,
          do:
            "parameter #{parameter["name"]}: registry:#{name} has no version (it reads the draft)"

    definitions ++ steps ++ parameters
  end

  defp draft?(reference), do: reference |> Closure.split_version() |> elem(1) |> Semver.draft?()
end
