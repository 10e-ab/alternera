defmodule ReactiveProxyWeb.Search.Targets do
  @moduledoc """
  The registry of traffic types the Search page offers, in tab order.

  The first entry is the default: a URL without `search_type`, or with a
  value nobody recognises, searches it.
  """

  alias ReactiveProxyWeb.Search.Targets.{
    HttpExchanges,
    InboundConnections,
    OutboundConnections,
    SslErrors,
    WebSocketMessages,
    WebSocketSessions
  }

  # The monitor's order: sessions before their messages, connections
  # (inbound, then outbound, as its sub-tabs) before SSL errors.
  @targets [
    HttpExchanges,
    WebSocketSessions,
    WebSocketMessages,
    InboundConnections,
    OutboundConnections,
    SslErrors
  ]

  @doc "Every target, in the order the type strip shows them."
  @spec all() :: [module()]
  def all, do: @targets

  @doc "The target a URL without `search_type` searches."
  @spec default() :: module()
  def default, do: hd(@targets)

  @doc "The `search_type` values, in strip order."
  @spec ids() :: [String.t()]
  def ids, do: Enum.map(@targets, & &1.id())

  @doc "Looks a target up by its `search_type` value."
  @spec fetch(String.t() | nil) :: {:ok, module()} | :error
  def fetch(id) when is_binary(id) do
    case Enum.find(@targets, &(&1.id() == id)) do
      nil -> :error
      target -> {:ok, target}
    end
  end

  def fetch(_id), do: :error

  @doc """
  The target for a `search_type` value, falling back to the default. A
  value that names no target is logged: it came from a link or a hand-edited
  URL, and the page silently showing HTTP instead would be hard to explain.
  """
  @spec resolve(String.t() | nil) :: module()
  def resolve(nil), do: default()
  def resolve(""), do: default()

  def resolve(id) when is_binary(id) do
    case fetch(id) do
      {:ok, target} ->
        target

      :error ->
        require Logger
        Logger.warning("[Search] Unknown search_type #{inspect(id)}, showing #{default().id()}")
        default()
    end
  end
end
