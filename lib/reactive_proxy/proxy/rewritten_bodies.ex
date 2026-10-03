defmodule ReactiveProxy.Proxy.RewrittenBodies do
  @moduledoc """
  Reads the bodies a routing rule's body transformation rewrote, which the
  recorder keeps next to an exchange's own bodies in `rewritten_bodies`
  (`HttpExchangeRecorder.store_rewritten_bodies/3`).

  An exchange's `request_*` / `response_*` body columns hold the bodies as
  the client and the upstream sent them; these are what the rules turned
  them into, decoded. Displaying one is subject to the same masking as the
  originals: callers run the result through it.
  """

  require Logger

  alias ReactiveProxy.BodyStorage

  @type side :: :request | :response

  @doc "Whether the exchange has a rewritten body on `side`."
  @spec rewritten?(map(), side()) :: boolean()
  def rewritten?(exchange, side), do: entry(exchange, side) != nil

  @doc """
  The rewritten body on `side`: `{:ok, body, content_type}`, `:none` when the
  rules left that side alone, or `{:error, reason}` when it was rewritten but
  cannot be read (it could not be stored, or its file is gone).
  """
  @spec read(map(), side()) :: {:ok, binary(), String.t() | nil} | :none | {:error, term()}
  def read(exchange, side) do
    case entry(exchange, side) do
      nil -> :none
      entry -> read_entry(entry, exchange)
    end
  end

  @doc "The stored size of the rewritten body on `side`, or nil."
  @spec size(map(), side()) :: non_neg_integer() | nil
  def size(exchange, side) do
    case entry(exchange, side) do
      %{"size" => size} -> size
      _ -> nil
    end
  end

  defp entry(exchange, side) do
    case Map.get(exchange, :rewritten_bodies) || Map.get(exchange, "rewritten_bodies") do
      %{} = bodies -> Map.get(bodies, to_string(side))
      _ -> nil
    end
  end

  defp read_entry(%{"storage_type" => "inline_text", "text" => text} = entry, _exchange),
    do: {:ok, text, entry["content_type"]}

  defp read_entry(%{"storage_type" => "file", "file_path" => path} = entry, exchange) do
    # SECURITY: the path comes from a database row; read only inside this
    # exchange's tenant storage.
    if BodyStorage.within_tenant_storage?(path, tenant_id(exchange)) do
      case File.read(path) do
        {:ok, body} ->
          {:ok, body, entry["content_type"]}

        {:error, reason} ->
          Logger.warning("Rewritten body file #{path} cannot be read: #{inspect(reason)}")
          {:error, reason}
      end
    else
      Logger.error("Rewritten body path outside the tenant's storage refused: #{path}")
      {:error, :outside_storage}
    end
  end

  defp read_entry(%{"storage_type" => "capture_failed"}, _exchange), do: {:error, :capture_failed}
  defp read_entry(_entry, _exchange), do: {:error, :unreadable}

  defp tenant_id(exchange), do: Map.get(exchange, :tenant_id) || Map.get(exchange, "tenant_id")
end
