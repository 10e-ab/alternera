defmodule AlterneraProxyWeb.OpenApiPlug do
  @moduledoc """
  Serves the OpenAPI spec without authentication.
  This allows SwaggerUI to fetch the spec without requiring a token.
  The spec is cached in a persistent_term to avoid regenerating on every request.
  """

  @behaviour Plug

  @cache_key {__MODULE__, :spec}

  @domains [
             AlterneraProxy.Pipelines,
             AlterneraProxy.Proxy,
             AlterneraProxy.Testing,
             AlterneraProxy.Accounts,
             AlterneraProxy.SSL
           ] ++ AlterneraProxy.Resources.Registry.domains()

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    spec_json = get_or_generate_spec()

    # Use relative path for server URL to avoid host header injection
    json =
      case Jason.decode(spec_json) do
        {:ok, spec_map} ->
          spec_map
          |> AlterneraProxyWeb.FeatureFlagRoutes.filter_open_api()
          |> Map.put("servers", [%{"url" => "/api/json", "description" => "JSON:API"}])
          |> Jason.encode!()

        _ ->
          spec_json
      end

    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(200, json)
  end

  defp get_or_generate_spec do
    # Skip cache in dev to pick up code changes
    if Application.get_env(:alternera_proxy, :env) == :dev do
      generate_spec()
    else
      case :persistent_term.get(@cache_key, nil) do
        nil ->
          json = generate_spec()
          :persistent_term.put(@cache_key, json)
          json

        cached ->
          cached
      end
    end
  end

  defp generate_spec do
    spec = AshJsonApi.OpenApi.spec(%{domains: @domains})
    Jason.encode!(spec)
  end
end
