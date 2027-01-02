defmodule Alternera.Licensing.Store do
  @moduledoc """
  Persistence facade for the installation's licence key.

  Wraps `Alternera.Accounts.InstallationSettings` (a global, singleton
  Ash resource — one row per installation) so callers never touch that
  resource, its actor, or its policy bypass directly. This module only
  stores and retrieves the opaque, signed licence key string; verifying and
  decoding it is `Alternera.Licensing.License`'s job.

  Every write and read goes through as `Alternera.SystemActor`,
  `authorize?: false` — the web layer is responsible for authorizing the
  operator action before calling here.
  """

  require Logger

  alias Alternera.Accounts.InstallationSettings
  alias Alternera.KeptReads
  alias Alternera.SystemActor

  @doc """
  The stored licence key, or `nil` when no row exists yet or the column is
  nil.
  """
  @spec fetch_key() :: {:ok, String.t() | nil} | {:error, term()}
  def fetch_key do
    row =
      KeptReads.read({:installation_settings}, fn ->
        Ash.read(InstallationSettings, actor: actor(), authorize?: false)
      end)

    case row do
      {:ok, [%InstallationSettings{license_key: key} | _]} ->
        {:ok, key}

      {:ok, []} ->
        {:ok, nil}

      {:error, error} = result ->
        Logger.error("[Licensing.Store] failed to fetch licence key: #{inspect(error)}")
        result
    end
  end

  @doc """
  Store `key` as the installation's licence key, creating the singleton row
  if it does not exist yet.
  """
  @spec put_key(String.t()) :: :ok | {:error, term()}
  def put_key(key) do
    case InstallationSettings.set_license_key(key, actor: actor(), authorize?: false) do
      {:ok, _settings} ->
        :ok

      {:error, error} = result ->
        Logger.error("[Licensing.Store] failed to store licence key: #{inspect(error)}")
        result
    end
  end

  @doc """
  Clear the installation's licence key. Succeeds (`:ok`) even when no row
  exists yet.
  """
  @spec clear_key() :: :ok | {:error, term()}
  def clear_key do
    case InstallationSettings.clear_license_key(actor: actor(), authorize?: false) do
      {:ok, _settings} ->
        :ok

      {:error, error} = result ->
        Logger.error("[Licensing.Store] failed to clear licence key: #{inspect(error)}")
        result
    end
  end

  defp actor, do: SystemActor.new()
end
