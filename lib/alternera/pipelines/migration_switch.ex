defmodule Alternera.Pipelines.MigrationSwitch do
  @moduledoc """
  What keeps a migration's pipeline from answering in an environment: it has to
  be one the environment would run, so enabled, and in its release where releases
  decide. `Validations.MigrationAnswer` refuses the switch for it, and the
  screens and the MCP tools say it before anyone asks for one
  (`Testing.MigrationState`).
  """

  alias Alternera.Pipelines.EnvironmentReleases
  alias Alternera.Pipelines.MigrationSite

  @typedoc "What a tenant's environments run, read once for all of its migrations."
  @type runs ::
          {:ok, %{environments: %{String.t() => map()}, columns: [EnvironmentReleases.column()]}}
          | :error

  @typedoc "Why the pipeline cannot answer, and what to do about it as a sentence's end."
  @type blocked :: {:no_pipeline | :off | :not_released | :unread, String.t()}

  @doc "What the tenant's environments run, or `:error` (logged)."
  @spec runs(String.t()) :: runs()
  def runs(tenant_id) do
    with {:ok, environments} <- MigrationSite.environments(tenant_id),
         {:ok, columns} <- EnvironmentReleases.overview(tenant_id),
         do: {:ok, %{environments: environments, columns: columns}}
  end

  @doc """
  What keeps `pipeline` from answering what comes in through `reverse_site`, or
  nil. `runs` is `runs/1`'s, or a function that reads it when it is needed.
  """
  @spec blocked(map() | nil, map(), runs() | (-> runs())) :: blocked() | nil
  def blocked(nil, _reverse_site, _runs), do: {:no_pipeline, "add the new pipeline first"}

  def blocked(%{enabled: false, name: name}, _reverse_site, _runs),
    do: {:off, "switch the pipeline #{name} on first"}

  def blocked(pipeline, reverse_site, read) when is_function(read, 0),
    do: blocked(pipeline, reverse_site, read.())

  def blocked(_pipeline, _reverse_site, :error),
    do: {:unread, "what the environment runs could not be read"}

  def blocked(pipeline, reverse_site, {:ok, %{environments: environments, columns: columns}}) do
    environment = MigrationSite.environment(reverse_site, environments)
    key = if environment, do: environment.id, else: :default

    case Enum.find(columns, &(&1.key == key)) do
      # Saved, without the licence: it follows saves.
      nil ->
        nil

      %{items: items, name: name} ->
        if not Map.has_key?(items, to_string(pipeline.id)) do
          where = if environment, do: name, else: "Live (default)"
          {:not_released, "make a release with #{pipeline.name} live in #{where} first"}
        end
    end
  end
end
