defmodule AlterneraProxy.Pipelines.ApiDefinitions.DraftLinks do
  @moduledoc """
  The links of a pipeline to something unreleased, which a pipeline
  release refuses (`Changes.ApplyRelease`): a released pipeline reads only
  released contracts, so what it checks against changes only with a
  release.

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
    messages =
      set
      |> Enum.sort()
      |> Enum.flat_map(fn {id, revision} ->
        case Revisions.fetch_whole(tenant_id, id, revision) do
          {:ok, pipeline, _saved_at} ->
            for message <- of(pipeline), do: "#{pipeline.name}: #{message}"

          {:error, error} ->
            Logger.warning(
              "Pipeline #{id} revision #{revision} of tenant #{tenant_id} could not be read " <>
                "for its draft links: #{inspect(error)}"
            )

            []
        end
      end)

    if messages == [], do: :ok, else: {:error, {:draft_links, messages}}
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
