defmodule Alternera.Pipelines.Validations.MigrationAnswer do
  @moduledoc """
  Whether a migration's pipeline may answer, or be compared, in an environment
  (`Pipelines.MigrationSite`). To answer it has to be one the environment
  would run: enabled, and released there where releases decide. To be compared
  it only has to exist while the other platform answers; once the pipeline does,
  the other platform has to be one that can be asked too
  (`MigrationSite.asks?/2`), and still needed. It is done only where the pipeline
  answers.
  """
  use Ash.Resource.Validation

  require Logger

  alias Alternera.Pipelines.EnvironmentReleases
  alias Alternera.Pipelines.MigrationSite
  alias Alternera.Pipelines.MigrationUnit
  alias Ash.Error.Changes.InvalidAttribute

  @impl true
  def validate(changeset, _opts, _context) do
    answers = Ash.Changeset.get_attribute(changeset, :answers)
    compare? = Ash.Changeset.get_attribute(changeset, :compare)

    cond do
      changeset.action.name == :answer and answers == :new ->
        may_answer(changeset.data)

      changeset.action.name == :compare and compare? ->
        may_compare(changeset.data)

      changeset.action.name == :finish and Ash.Changeset.get_attribute(changeset, :done) ->
        may_finish(changeset.data)

      true ->
        :ok
    end
  end

  defp may_finish(%{answers: :new}), do: :ok
  defp may_finish(_site), do: refuse(:done, "the old platform still answers here")

  defp may_compare(%{answers: :new, done: true}),
    do: refuse(:compare, "it is marked as done here")

  defp may_compare(%{answers: :new} = site) do
    with {:ok, _pipeline} <- pipeline(site, :compare),
         {:ok, site} <- load(site, [:unit, :reverse_site], :compare) do
      case MigrationSite.asks?(site.unit, site.reverse_site) do
        :ok ->
          :ok

        :writes ->
          refuse(
            :compare,
            "the new pipeline answers here, and the old platform would do each request twice"
          )

        :no_upstream ->
          refuse(:compare, "the site has no old platform behind it")

        :sign_in ->
          refuse(
            :compare,
            "the site asks clients to sign in, and what they sign in with is not recorded"
          )
      end
    end
  end

  defp may_compare(site) do
    with {:ok, _pipeline} <- pipeline(site, :compare), do: :ok
  end

  defp may_answer(site) do
    with {:ok, pipeline} <- pipeline(site, :answers),
         :ok <- enabled(pipeline),
         {:ok, site} <- load(site, [:reverse_site], :answers) do
      runs_in(pipeline, site)
    end
  end

  defp enabled(%{enabled: true}), do: :ok
  defp enabled(%{name: name}), do: refuse(:answers, "switch the pipeline #{name} on first")

  defp runs_in(pipeline, site) do
    tenant_id = to_string(site.tenant_id)

    with {:ok, environments} <- MigrationSite.environments(tenant_id),
         environment = MigrationSite.environment(site.reverse_site, environments),
         key = if(environment, do: environment.id, else: :default),
         {:ok, columns} <- EnvironmentReleases.overview(tenant_id),
         %{items: items, name: name} <- Enum.find(columns, &(&1.key == key)) do
      if Map.has_key?(items, to_string(pipeline.id)),
        do: :ok,
        else:
          refuse(
            :answers,
            "make a release with #{pipeline.name} live in #{if environment, do: name, else: "Live (default)"} first"
          )
    else
      # Saved, without the licence: it follows saves.
      nil -> :ok
      :error -> refuse(:answers, "what the environment runs could not be read")
    end
  end

  defp pipeline(site, field) do
    case load(site, [unit: [:pipeline]], field) do
      {:ok, %{unit: %MigrationUnit{pipeline: %{} = pipeline}}} -> {:ok, pipeline}
      {:ok, _none} -> refuse(field, "add the new pipeline first")
      error -> error
    end
  end

  defp load(site, load, field) do
    with {:error, error} <- Ash.load(site, load, tenant: site.tenant_id, authorize?: false) do
      Logger.error("Migration site #{site.id} was not read: #{inspect(error)}")
      refuse(field, "the migration could not be read")
    end
  end

  defp refuse(field, message),
    do: {:error, InvalidAttribute.exception(field: field, message: message)}
end
