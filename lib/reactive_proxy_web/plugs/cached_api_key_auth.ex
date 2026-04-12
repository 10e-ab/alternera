defmodule ReactiveProxyWeb.Plugs.CachedApiKeyAuth do
  @moduledoc """
  Caching wrapper around `AshAuthentication.Strategy.ApiKey.Plug`.

  Caches successful API key authentications in ETS for a short TTL to avoid
  hitting the database on every MCP tool call. The MCP protocol makes many
  rapid requests (tool calls, SSE polling) and each one triggers a full
  api_keys + tenants query pair without caching.
  """

  @behaviour Plug

  alias AshAuthentication.Strategy.ApiKey.Plug, as: ApiKeyPlug
  alias ReactiveProxy.Settings.Defaults

  @table :mcp_api_key_cache

  @impl true
  def init(opts) do
    inner_opts = ApiKeyPlug.init(opts)
    # Note: plug init/1 runs at compile time in router pipelines, so we cannot
    # read runtime config here. TTL is read in call/2 via persistent_term instead.
    %{inner_opts: inner_opts}
  end

  @impl true
  def call(conn, %{inner_opts: inner_opts}) do
    # persistent_term seeded by HttpProxyServer.init/1; falls back to Defaults in tests.
    ttl_ms =
      :persistent_term.get(
        {__MODULE__, :ttl_ms},
        Defaults.api_key_cache_ttl_ms()
      )

    ensure_table()

    case extract_api_key(conn, inner_opts.header_prefix) do
      {:ok, api_key} ->
        case cache_lookup(api_key, ttl_ms) do
          {:ok, subject} ->
            conn
            |> Ash.PlugHelpers.set_actor(subject)
            |> Plug.Conn.assign(inner_opts.assign, subject)

          :miss ->
            conn = ApiKeyPlug.call(conn, inner_opts)

            if not conn.halted and Map.has_key?(conn.assigns, inner_opts.assign) do
              cache_put(api_key, conn.assigns[inner_opts.assign])
            end

            conn
        end

      _ ->
        ApiKeyPlug.call(conn, inner_opts)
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

  defp cache_lookup(api_key, ttl_ms) do
    # Guard against the ETS table being destroyed between ensure_table() and
    # this lookup. This race occurs in test environments where async tests
    # share the lazily-created table: if the owner process exits, the table
    # disappears. We check existence explicitly rather than rescuing a broad
    # ArgumentError which could mask unrelated bugs.
    if :ets.whereis(@table) == :undefined do
      :miss
    else
      case :ets.lookup(@table, api_key) do
        [{^api_key, subject, inserted_at}] ->
          if System.monotonic_time(:millisecond) - inserted_at < ttl_ms do
            {:ok, subject}
          else
            :ets.delete(@table, api_key)
            :miss
          end

        [] ->
          :miss
      end
    end
  end

  defp cache_put(api_key, subject) do
    ensure_table()
    :ets.insert(@table, {api_key, subject, System.monotonic_time(:millisecond)})
  rescue
    ArgumentError -> :ok
  end

  @doc """
  An `on_error` callback that does nothing, allowing the next plug to try.
  Used in pipelines that support multiple auth resource types (e.g. Tenant OR User).
  """
  def passthrough_on_error(conn, _error), do: conn
end
