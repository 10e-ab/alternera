defmodule ReactiveProxyWeb.Plugs.CachedApiKeyAuth do
  @moduledoc """
  Caching wrapper around `AshAuthentication.Strategy.ApiKey.Plug`.

  Caches successful API key authentications in ETS for a short TTL to avoid
  hitting the database on every MCP tool call. The MCP protocol makes many
  rapid requests (tool calls, SSE polling) and each one triggers a full
  api_keys + tenants query pair without caching.
  """

  @behaviour Plug

  @table :mcp_api_key_cache
  @ttl_ms 60_000

  @impl true
  def init(opts) do
    inner_opts = AshAuthentication.Strategy.ApiKey.Plug.init(opts)
    %{inner_opts: inner_opts}
  end

  @impl true
  def call(conn, %{inner_opts: inner_opts}) do
    ensure_table()

    case extract_api_key(conn, inner_opts.header_prefix) do
      {:ok, api_key} ->
        case cache_lookup(api_key) do
          {:ok, subject} ->
            conn
            |> Ash.PlugHelpers.set_actor(subject)
            |> Plug.Conn.assign(inner_opts.assign, subject)

          :miss ->
            conn = AshAuthentication.Strategy.ApiKey.Plug.call(conn, inner_opts)

            if not conn.halted and Map.has_key?(conn.assigns, inner_opts.assign) do
              cache_put(api_key, conn.assigns[inner_opts.assign])
            end

            conn
        end

      _ ->
        AshAuthentication.Strategy.ApiKey.Plug.call(conn, inner_opts)
    end
  end

  defp ensure_table do
    case :ets.whereis(@table) do
      :undefined ->
        try do
          :ets.new(@table, [:set, :public, :named_table, read_concurrency: true])
        rescue
          ArgumentError -> :ok
        end

      _ ->
        :ok
    end
  end

  defp extract_api_key(conn, prefix) do
    case Plug.Conn.get_req_header(conn, "authorization") do
      [header_value | _] ->
        if String.starts_with?(header_value, prefix) do
          {:ok, String.replace_prefix(header_value, prefix, "")}
        else
          :error
        end

      _ ->
        :error
    end
  end

  defp cache_lookup(api_key) do
    case :ets.lookup(@table, api_key) do
      [{^api_key, subject, inserted_at}] ->
        if System.monotonic_time(:millisecond) - inserted_at < @ttl_ms do
          {:ok, subject}
        else
          :ets.delete(@table, api_key)
          :miss
        end

      [] ->
        :miss
    end
  end

  defp cache_put(api_key, subject) do
    :ets.insert(@table, {api_key, subject, System.monotonic_time(:millisecond)})
  end
end
