defmodule Alternera.Pipelines.EnvironmentSettings do
  @moduledoc """
  An environment's `settings` applied to the requests that run in it: the
  Configuration step's keys (`Pipelines.SettingOverrides`) as directives,
  the lowest layer under the pipelines' own. A Configuration step that sets
  a key wins over the environment for the requests its pipeline matches; the
  redaction lists add to each other (`Runner.merge_directives/1`).

  The layer goes in at two places. `Pipelines.Engine.apply_pipelines/3`
  puts it under the merged directives it hands the doors, so it reaches the
  forwarder and the recording when no pipeline matched too; the runner
  starts an exchange's directives from it (`Runner.exchange/1`), so a step
  that reads them while the pipelines run (the Request step's
  `pipeline_calls_send_traceparent`, the error detail stamped on a failing
  step) sees it. A decision that could not be made, or raised, still runs
  under it (`ProxyHook.decision_failed/3`, `decision_errored/1`), and an
  error no step stamped is answered at its `error_detail`
  (`Runner.fail_closed_answer/3`).

  The request's environment is the one the door put on its `auth_info`
  (`Pipelines.TenantVars.environment/1`). A run with no request (a schedule,
  a consumer) has none and gets nothing here. Without the `environments`
  licence nothing applies, whatever is stored; unlike the Configuration
  step's keys, these do not need `configuration_plugin`.

  `source/1` reads the environment's `source` with them, from the same
  cached row, for `Pipelines.EnvironmentReleases`.

  An environment's settings are read once and cached (`Proxy.TtlCache`) for
  `auth_cache_ttl_ms`, as `Proxy.RequestEnvironment` caches which
  environment a request runs in. Writing or deleting an environment drops
  its entry on this node (`forget/1`); other nodes keep theirs until the TTL
  runs out. A failed read is logged and applies nothing for that request;
  nothing is cached, so the next request reads again. A stored value the
  parser no longer reads is logged and skipped, the others apply.
  """

  require Logger

  alias Alternera.Licensing
  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.SettingOverrides
  alias Alternera.Pipelines.TenantVars
  alias Alternera.Proxy.TtlCache
  alias Alternera.Settings.Defaults

  @table :pipelines_environment_settings_cache

  @doc "Creates the cache table if it does not exist. Called at application start."
  @spec init_cache() :: :ok
  def init_cache, do: TtlCache.init(@table)

  @doc """
  The directives of the environment `request` runs in, `%{}` for none or
  without the licence.
  """
  @spec for_request(map() | nil) :: SettingOverrides.t()
  def for_request(request) do
    case TenantVars.environment(request) do
      nil -> %{}
      environment_id -> directives(environment_id)
    end
  end

  @doc """
  `directives` with the environment's of `request` beneath them: what a key
  of `directives` sets wins, the redaction lists add up.
  """
  @spec under(map(), map() | nil) :: map()
  def under(directives, request) do
    case for_request(request) do
      empty when empty == %{} -> directives
      environment -> Runner.merge_directives([environment, directives || %{}])
    end
  end

  @doc "The directives of environment `environment_id`, `%{}` without the licence."
  @spec directives(String.t()) :: SettingOverrides.t()
  def directives(environment_id) when is_binary(environment_id) do
    case read(environment_id) do
      {:ok, %{directives: directives}} -> directives
      _none -> %{}
    end
  end

  @doc """
  Which pipelines the requests of environment `environment_id` run
  (`Testing.Environment`'s `source`, `Pipelines.EnvironmentReleases`):
  `:releases` or `:saves`; nil without the licence, for an environment
  that is gone, or when it could not be read (logged).
  """
  @spec source(String.t()) :: :releases | :saves | nil
  def source(environment_id) when is_binary(environment_id) do
    case read(environment_id) do
      {:ok, %{source: source}} -> source
      _none -> nil
    end
  end

  # The environment's cached row, read through the cache, under the licence.
  defp read(environment_id) do
    if Licensing.feature_enabled?(:environments) do
      TtlCache.fetch(@table, environment_id, Defaults.auth_cache_ttl_ms(), fn ->
        load(environment_id)
      end)
    else
      :unlicensed
    end
  end

  @doc "Drops the cached settings of one environment."
  @spec forget(String.t()) :: :ok
  def forget(environment_id), do: TtlCache.delete(@table, environment_id)

  @doc "Drops every cached entry."
  @spec clear() :: :ok
  def clear, do: TtlCache.clear(@table)

  # Plain SQL: one column, read on the request path. A deleted environment
  # (the request's `auth_info` outlived it) has no settings.
  defp load(environment_id) do
    case Ecto.UUID.dump(environment_id) do
      {:ok, raw} ->
        case Alternera.Repo.query(
               "SELECT settings, source FROM environments WHERE id = $1",
               [raw]
             ) do
          {:ok, %{rows: [[settings, source]]}} ->
            {:ok, %{directives: parse(environment_id, settings), source: source_of(source)}}

          {:ok, %{rows: []}} ->
            {:ok, %{directives: %{}, source: nil}}

          {:error, error} ->
            unread(environment_id, error)
        end

      :error ->
        {:ok, %{directives: %{}, source: nil}}
    end
  rescue
    error -> unread(environment_id, Exception.message(error))
  end

  defp source_of("saves"), do: :saves
  defp source_of(_releases), do: :releases

  defp parse(environment_id, settings) do
    {overrides, invalid} = SettingOverrides.parse(settings)

    if invalid != [] do
      Logger.warning(
        "Environment #{environment_id} stores setting(s) that no longer read, skipped: " <>
          Enum.map_join(invalid, ", ", &SettingOverrides.describe_invalid/1)
      )
    end

    overrides
  end

  defp unread(environment_id, error) do
    Logger.error(
      "Could not read the settings of environment #{environment_id}; " <>
        "the request runs with the tenant's: #{inspect(error)}"
    )

    :unread
  end
end
