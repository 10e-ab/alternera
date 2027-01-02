defmodule Alternera.DatabaseOfflineMode do
  @moduledoc """
  The installation's Database offline mode (Admin → Offline mode): whether
  the node keeps a health check of the database
  (`Alternera.Proxy.DatabaseHealth`) and may write recordings to disk
  (`Alternera.Proxy.RecordingSpool`), and how much room they may take.

  Off, which is the default, everything behaves as without it: the recording
  buffers notice an outage when an insert fails, and a tenant that chose
  Spool to disk is held as under Back pressure.

  The setting is read while the database is away, so it is a
  `:persistent_term` snapshot. `Loader` takes it at boot, re-reads it every
  minute and when another node announces a save on `pubsub_topic/0`; the node
  that saved replaces its own before it announces.

  ## The key

  What goes to disk is encrypted with a key derived from the installation's
  (`CLOAK_KEY`). The key a development node falls back to is in the public
  repository, so files encrypted with it are readable by anyone: with that
  key in use the mode cannot be turned on, and a stored switch counts as off.

  The snapshot is global to the VM: a test that sets it is `async: false` and
  clears it on exit (`clear/0`).
  """

  alias Alternera.KeptReads
  alias Alternera.ScopedEnv

  @key {__MODULE__, :settings}
  @pubsub_topic "database_offline_mode"
  @public_key "dev-only-cloak-key-32-bytes-long"
  @min_bytes 100 * 1_048_576
  @default_bytes 10 * 1_073_741_824

  @type settings :: %{enabled: boolean(), spool_max_bytes: pos_integer()}

  @doc "What applies until the setting has been read, and on a new installation."
  @spec defaults() :: settings()
  def defaults, do: %{enabled: false, spool_max_bytes: @default_bytes}

  @doc "The least room the spool may be given, in bytes."
  @spec min_spool_bytes() :: pos_integer()
  def min_spool_bytes, do: @min_bytes

  @doc "The setting as this node last read it."
  @spec settings() :: settings()
  def settings, do: :persistent_term.get(@key, defaults())

  @doc "Whether the setting has been read on this node since it started."
  @spec known?() :: boolean()
  def known?, do: :persistent_term.get(@key, nil) != nil

  @doc "Whether the mode is on here: switched on, and the key is the installation's own."
  @spec enabled?() :: boolean()
  def enabled?, do: settings().enabled and not public_key?()

  @doc "The room the spool may take on this node, in bytes."
  @spec spool_max_bytes() :: pos_integer()
  def spool_max_bytes, do: settings().spool_max_bytes

  @doc """
  Replaces the snapshot and tells this node's processes that follow the
  setting (`subscribe_local/0`). An unchanged one is not written again:
  rewriting a persistent term makes the VM scan every process.
  """
  @spec put(settings()) :: :ok
  def put(%{enabled: _, spool_max_bytes: _} = settings) do
    KeptReads.keep(settings.enabled and not public_key?())

    if :persistent_term.get(@key, nil) != settings do
      :persistent_term.put(@key, settings)

      Phoenix.PubSub.local_broadcast(
        Alternera.PubSub,
        local_topic(),
        {:database_offline_mode, settings}
      )
    end

    :ok
  end

  @doc "Drops the snapshot: the mode is then off."
  @spec clear() :: :ok
  def clear do
    :persistent_term.erase(@key)
    KeptReads.keep(false)
    :ok
  end

  @doc "Subscribes the caller to `{:database_offline_mode, settings}` when this node's setting changes."
  @spec subscribe_local() :: :ok | {:error, term()}
  def subscribe_local, do: Phoenix.PubSub.subscribe(Alternera.PubSub, local_topic())

  @doc "The topic a save is announced on to the other nodes, as `{:database_offline_mode_changed, node}`."
  @spec pubsub_topic() :: String.t()
  def pubsub_topic, do: @pubsub_topic

  @doc "Announces a save made on this node to the others."
  @spec broadcast_change() :: :ok | {:error, term()}
  def broadcast_change do
    Phoenix.PubSub.broadcast(
      Alternera.PubSub,
      @pubsub_topic,
      {:database_offline_mode_changed, node()}
    )
  end

  defp local_topic, do: @pubsub_topic <> ":local"

  @doc """
  Whether the installation's key is the one in the public repository, or none
  at all, or not 256 bits: nothing may then be written to disk under it.
  """
  @spec public_key?() :: boolean()
  def public_key?, do: not match?([_ | _], encryption_keys())

  @doc """
  The installation's keys that may protect files, the one in use first and
  then a retired one (`RETIRED_CLOAK_KEY`), which older files were written
  with. Empty when the one in use is the public key.
  """
  @spec encryption_keys() :: [binary()]
  def encryption_keys do
    keys =
      for {_label, {_cipher, opts}} <- ScopedEnv.get(Alternera.Vault, [])[:ciphers] || [],
          key = opts[:key],
          do: key

    case keys do
      [current | _] when current != @public_key and byte_size(current) == 32 ->
        keys |> Enum.filter(&(byte_size(&1) == 32 and &1 != @public_key)) |> Enum.uniq()

      _public_or_none ->
        []
    end
  end
end
