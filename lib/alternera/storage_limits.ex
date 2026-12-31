defmodule Alternera.StorageLimits do
  @moduledoc """
  How much one tenant may store, and how much disk space the node keeps free.

  Three kinds are limited, each in bytes per tenant:

  * `:recorded_files` — the body files under the body storage directory: what
    was recorded, WebSocket messages, and mocks' body files
    (`Alternera.StorageUsage` counts them);
  * `:documents` — the files uploaded to requests, systems and people
    (`Conversations.Changes.WithinDocumentLimits`);
  * `:simulation_copies` — the recorded windows simulations keep
    (`Testing.Simulator.Recording`).

  A tenant's own limit (`recorded_files_max_bytes`, `documents_max_bytes`,
  `simulation_copies_max_bytes` on `Accounts.Tenant`) is a super admin's to
  set. Empty, the installation's applies: `config :alternera,
  :storage_limits`, from the `ALTERNERA_STORAGE_…` environment variables. In
  both, 0 is no limit.

  A limit that is reached stops new data. Nothing stored is deleted for it.
  """

  alias Alternera.ScopedEnv
  alias Alternera.SettingsCache

  @gib 1_073_741_824

  @defaults [
    recorded_files_max_bytes: 50 * @gib,
    documents_max_bytes: 5 * @gib,
    simulation_copies_max_bytes: 5 * @gib,
    documents_per_subject: 200,
    min_free_disk_bytes: 5 * @gib
  ]

  @fields %{
    recorded_files: :recorded_files_max_bytes,
    documents: :documents_max_bytes,
    simulation_copies: :simulation_copies_max_bytes
  }

  @type kind :: :recorded_files | :documents | :simulation_copies

  @doc "The limited kinds, in the order they are shown."
  @spec kinds() :: [kind()]
  def kinds, do: [:recorded_files, :documents, :simulation_copies]

  @doc "The `Accounts.Tenant` attribute holding a tenant's own limit for `kind`."
  @spec field(kind()) :: atom()
  def field(kind), do: Map.fetch!(@fields, kind)

  @doc "The most bytes of `kind` the tenant may store; 0 is no limit."
  @spec max_bytes(String.t() | nil, kind()) :: non_neg_integer()
  def max_bytes(tenant_id, kind) do
    case SettingsCache.get_setting(tenant_id, field(kind), nil) do
      bytes when is_integer(bytes) and bytes >= 0 -> bytes
      _none -> default_max_bytes(kind)
    end
  end

  @doc "The installation's limit for `kind`, which a tenant without its own has."
  @spec default_max_bytes(kind()) :: non_neg_integer()
  def default_max_bytes(kind), do: setting(field(kind))

  @doc "The most uploaded files one request, system or person may have; 0 is no limit."
  @spec documents_per_subject() :: non_neg_integer()
  def documents_per_subject, do: setting(:documents_per_subject)

  @doc """
  The free space below which no large body is written to disk, whatever the
  tenant has left; 0 turns the check off.
  """
  @spec min_free_disk_bytes() :: non_neg_integer()
  def min_free_disk_bytes, do: setting(:min_free_disk_bytes)

  @doc """
  A number of bytes in words, in the largest unit it fills: `"50 GB"`,
  `"1.5 GB"`, `"300 bytes"`. A GB is 1024 MB.
  """
  @spec said(non_neg_integer()) :: String.t()
  def said(bytes) when bytes >= @gib, do: in_unit(bytes / @gib, "GB")
  def said(bytes) when bytes >= 1_048_576, do: in_unit(bytes / 1_048_576, "MB")
  def said(bytes) when bytes >= 1_024, do: in_unit(bytes / 1_024, "KB")
  def said(bytes), do: "#{bytes} bytes"

  defp in_unit(number, unit) do
    text = :erlang.float_to_binary(number, decimals: 1)
    "#{String.replace_suffix(text, ".0", "")} #{unit}"
  end

  defp setting(key) do
    case Keyword.get(ScopedEnv.get(:storage_limits, []), key) do
      value when is_integer(value) and value >= 0 -> value
      _unset -> Keyword.fetch!(@defaults, key)
    end
  end
end
