defmodule AlterneraWeb.OpenApiPlug do
  @moduledoc """
  Serves the OpenAPI spec without authentication.
  This allows SwaggerUI to fetch the spec without requiring a token.
  The spec is cached in a persistent_term to avoid regenerating on every request.

  A page that links to the API browser with `?tenant_id=<uuid>` (the
  Resources page's **API**) gets that tenant as the example of every
  `tenant_id` path parameter, which Swagger UI fills in when the reader
  tries a route. Swagger UI fetches the spec from a fixed URL, so the
  tenant comes from the fetch's `Referer`, the browser page's own URL
  (sent in full to the same origin); anything but a UUID there is ignored.
  """

  @behaviour Plug

  @cache_key {__MODULE__, :spec}

  @domains [
             Alternera.Pipelines,
             Alternera.Proxy,
             Alternera.Testing,
             Alternera.Accounts,
             Alternera.SSL,
             Alternera.Specs,
             Alternera.Intakes,
             Alternera.Work,
             Alternera.Conversations,
             Alternera.Landscape,
             Alternera.Alerts,
             Alternera.Mcp
           ] ++ Alternera.Resources.Registry.domains()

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
          |> AlterneraWeb.FeatureFlagRoutes.filter_open_api()
          |> Map.put("servers", [%{"url" => "/api/json", "description" => "JSON:API"}])
          |> prefill_tenant(referer_tenant(conn))
          |> Jason.encode!()

        _ ->
          spec_json
      end

    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(200, json)
  end

  defp referer_tenant(conn) do
    with [referer | _] <- Plug.Conn.get_req_header(conn, "referer"),
         %URI{query: query} when is_binary(query) <- URI.parse(referer),
         %{"tenant_id" => tenant_id} <- URI.decode_query(query),
         {:ok, uuid} <- Ecto.UUID.cast(tenant_id) do
      uuid
    else
      _ -> nil
    end
  end

  defp prefill_tenant(spec, nil), do: spec

  defp prefill_tenant(%{"paths" => paths} = spec, tenant_id) when is_map(paths) do
    paths =
      Map.new(paths, fn {path, operations} ->
        {path,
         Map.new(operations, fn
           {method, %{"parameters" => parameters} = operation} when is_list(parameters) ->
             {method,
              %{operation | "parameters" => Enum.map(parameters, &tenant_example(&1, tenant_id))}}

           other ->
             other
         end)}
      end)

    %{spec | "paths" => paths}
  end

  defp prefill_tenant(spec, _tenant_id), do: spec

  defp tenant_example(%{"name" => "tenant_id", "in" => "path"} = parameter, tenant_id),
    do: Map.put(parameter, "example", tenant_id)

  defp tenant_example(parameter, _tenant_id), do: parameter

  defp get_or_generate_spec do
    # Skip cache in dev to pick up code changes
    if Application.get_env(:alternera, :env) == :dev do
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
