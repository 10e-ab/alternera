defmodule AlterneraProxy.InstanceIdentity do
  @moduledoc """
  Stable identity for this running proxy instance across a multi-instance
  cluster.

  Running N instances against one shared database means several tables
  (`inbound_connections`, `outbound_connections`, `websocket_sessions`, the
  instance registry) need to distinguish "my rows" from "another instance's
  rows". Orphan-cleanup sweeps in particular MUST only touch rows they own —
  otherwise instance A booting would close instance B's live connections. This
  module provides the single stable identifier every writer stamps and every
  sweep filters on.

  Resolution order (first non-empty wins), computed once and cached in
  `:persistent_term`:

    1. `INSTANCE_ID` environment variable. Set this in multi-instance
       deployments to a value that is **stable across restarts** of "the same"
       instance (pod name, VM hostname, ordinal index, …). Sweep scoping relies
       on a restarted instance reclaiming the identity of its previous run so it
       can close its own pre-restart orphans; a value that changes every boot
       (e.g. a random UUID) would leave orphans for the cluster-wide sweeper
       instead — correct, but slower to reclaim.
    2. `node()` name as a string. The fallback for single-node dev and any
       deployment that does not set `INSTANCE_ID`. Node names must likewise be
       stable across restarts for scoping to behave; `:nonode@nohost` (a
       non-distributed node) is fine for the N=1 case.

  Everything degrades to today's single-instance behaviour when N=1: there is
  exactly one identity, so "scope to my instance" and "scope to everything"
  coincide.
  """

  @key {__MODULE__, :id}

  @doc """
  Computes and caches the instance identity. Call once at application boot
  (before the supervision tree) so every later `id/0` is a cheap
  `:persistent_term` read and the value is fixed for the life of the node.
  """
  @spec init() :: :ok
  def init do
    :persistent_term.put(@key, compute())
    :ok
  end

  @doc """
  Returns the stable instance identity string for this node.

  Lazily computes and caches on first use if `init/0` was not called (e.g. in
  tests). The computation is deterministic for a given boot, so a benign race
  between concurrent first callers just recomputes the same value.
  """
  @spec id() :: String.t()
  def id do
    case :persistent_term.get(@key, nil) do
      nil ->
        computed = compute()
        :persistent_term.put(@key, computed)
        computed

      cached ->
        cached
    end
  end

  defp compute do
    case System.get_env("INSTANCE_ID") do
      value when is_binary(value) ->
        case String.trim(value) do
          "" -> node_id()
          trimmed -> trimmed
        end

      _ ->
        node_id()
    end
  end

  defp node_id, do: Atom.to_string(node())
end
