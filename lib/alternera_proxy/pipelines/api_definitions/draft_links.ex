defmodule AlterneraProxy.Pipelines.ApiDefinitions.DraftLinks do
  @moduledoc """
  A pipeline release uses released API versions only
  (`ApiDefinitions.ApiVersions`): live traffic then always checks against
  a version with a name. A release (`Changes.ApplyRelease`), its activation
  and a pipeline added to a ready one (`Changes.EditSelection`) are
  refused while a pipeline they hold, at its revision, has a step that
  names an API definition and:

    * says `draft` as its own version; or
    * gives no version of its own, and the definition has no version in
      the versions the release records (its Active version when the
      release is made).

  A step with a version range of its own reads the release the range
  picks and passes. A Serve API docs step (a `:documents` field) reads
  each definition's newest release without a version of its own, so it is
  refused only for `draft`, the drafts of the definitions it lists or of
  every one. A rollback is not checked: it goes back to what was
  live. Registry references without a version (`registry:orders/Order`)
  are not refused: the release pins every schema at its stored revision.
  """

  require Logger

  alias AlterneraProxy.Pipelines.ApiDefinitions.ApiVersions
  alias AlterneraProxy.Pipelines.ApiDefinitions.StepSettings
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Revisions

  @shown 8

  @doc """
  Checks `set` (pipeline id => revision) of `tenant_id`, each pipeline read
  at its revision, against `versions` (definition id => version, what the
  release records): `:ok`, or `{:error, {:draft_links, messages}}`, each
  message naming the pipeline; `{:error, reason}` when the definitions
  cannot be read. A revision that cannot be read is left to the release's
  own check (`Revisions.pin/2`).
  """
  @spec check(String.t(), %{String.t() => pos_integer()}, ApiVersions.versions()) ::
          :ok | {:error, {:draft_links, [String.t()]}} | {:error, term()}
  def check(tenant_id, set, versions) do
    with {:ok, by_pipeline} <- by_pipeline(tenant_id, set, versions) do
      messages = by_pipeline |> Enum.sort() |> Enum.flat_map(&elem(&1, 1))
      if messages == [], do: :ok, else: {:error, {:draft_links, messages}}
    end
  end

  @doc """
  `check/3` against the Active versions as they are now
  (`ApiVersions.active/1`): what a release made now would record.
  """
  @spec enforce(String.t(), %{String.t() => pos_integer()}) ::
          :ok | {:error, {:draft_links, [String.t()]}} | {:error, term()}
  def enforce(tenant_id, set) do
    case ApiVersions.active(tenant_id) do
      {:ok, versions} -> check(tenant_id, set, versions)
      :error -> {:error, :api_versions_unread}
    end
  end

  @doc """
  The messages of `check/3` by pipeline id, for the pipelines of `set`
  that have any; each message names its pipeline. `versions` nil reads the
  Active versions now. `{:ok, map}` or `{:error, reason}` (logged).
  """
  @spec by_pipeline(String.t(), %{String.t() => pos_integer()}, ApiVersions.versions() | nil) ::
          {:ok, %{String.t() => [String.t()]}} | {:error, term()}
  def by_pipeline(tenant_id, set, versions \\ nil) do
    with {:ok, versions} <- versions_or_active(tenant_id, versions),
         {:ok, ids} <- StepSettings.ids_by_name(tenant_id) do
      {:ok,
       set
       |> Enum.flat_map(fn {id, revision} ->
         case Revisions.fetch_whole(tenant_id, id, revision) do
           {:ok, pipeline, _saved_at} ->
             case of(pipeline, ids, versions) do
               [] -> []
               messages -> [{id, for(message <- messages, do: "#{pipeline.name}: #{message}")}]
             end

           {:error, error} ->
             Logger.warning(
               "Pipeline #{id} revision #{revision} of tenant #{tenant_id} could not be read " <>
                 "for its API links: #{inspect(error)}"
             )

             []
         end
       end)
       |> Map.new()}
    end
  end

  defp versions_or_active(_tenant_id, %{} = versions), do: {:ok, versions}

  defp versions_or_active(tenant_id, nil) do
    case ApiVersions.active(tenant_id) do
      {:ok, versions} -> {:ok, versions}
      :error -> {:error, :api_versions_unread}
    end
  end

  @doc "The refusal `check/3`'s messages make, as one sentence and a list."
  @spec message([String.t()]) :: String.t()
  def message(messages) do
    {shown, rest} = Enum.split(messages, @shown)
    more = if rest == [], do: "", else: "; and #{length(rest)} more"

    "a release uses released API versions only: " <> Enum.join(shown, "; ") <> more
  end

  @doc """
  What of `pipeline` a release cannot take, as messages: `ids` the tenant's
  definitions by name, `versions` the versions the release records.
  """
  @spec of(map(), %{String.t() => String.t()}, ApiVersions.versions()) :: [String.t()]
  def of(pipeline, ids, versions) do
    for {label, key, name, version} <- StepSettings.links(Flow.sections(pipeline)),
        message <- link_message(key, name, version, ids, versions),
        uniq: true,
        do: "step #{label}: #{message}"
  end

  defp link_message(key, name, version, ids, versions) do
    cond do
      name == :all and StepSettings.own_version(version) == :draft ->
        ["#{key} reads the drafts of every API definition (give it a version range)"]

      StepSettings.own_version(version) == :draft ->
        ["#{key} #{name} reads the draft (leave its version empty to follow the Active version)"]

      StepSettings.own_version(version) != nil ->
        []

      true ->
        case Map.fetch(ids, name) do
          {:ok, id} when is_map_key(versions, id) -> []
          {:ok, _id} -> ["#{name} has no Active version: release it and make a version active"]
          # A name that is gone fails the pipeline's own save check.
          :error -> []
        end
    end
  end
end
