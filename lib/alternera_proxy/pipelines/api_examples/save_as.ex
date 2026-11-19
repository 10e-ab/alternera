defmodule AlterneraProxy.Pipelines.ApiExamples.SaveAs do
  @moduledoc """
  **Save as example** from a request with its response (a Replay's, or a
  recorded exchange's): the API definition the request is to, and the
  scenario it gives there (`ApiExamples.FromExchange`).

  Path parameters are taken as the request wrote them: the tenant's
  masking has no rule for the URL path.

  The definitions are read as the user. One covers the request when one of
  its hosts matches the request's (`HostPattern.match?/3`, as every host
  list of the tenant matches) and its path is under the definition's base
  path with an operation for it; among several, the first by name with an
  operation wins. The answer says why there is none: no definition for the host, or
  the first one's reason (outside its base path, no operation). Saving is
  for writers of the definition, which the example's tab checks on save.

  An example is plain text that Serve API may publish, so the tenant's own
  masking applies whoever saves it, even a viewer who may see the values:
  the query and both bodies are masked with the tenant's settings
  (`DataMasker`) and the tenant's masked headers are never taken, so what
  the tenant masks is left out (`FromExchange`).
  """

  require Logger

  alias AlterneraProxy.DataMasker
  alias AlterneraProxy.HostPattern
  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.ApiDefinitions
  alias AlterneraProxy.Pipelines.ApiExamples.FromExchange
  alias AlterneraProxy.Pipelines.ApiExamples.Listing
  alias AlterneraProxy.Settings

  @log "[ApiExamples.SaveAs]"

  @typedoc """
  The request as the viewer may read it: `url` in full, headers as
  `{name, value}` pairs, the body as stored, and the response (or nil).
  """
  @type request :: %{
          method: String.t(),
          url: String.t(),
          headers: [{String.t(), String.t()}],
          body: binary() | nil,
          response: map() | nil
        }

  @type found :: %{
          definition: map(),
          operation: String.t(),
          body: map(),
          left_out: [String.t()]
        }

  @doc """
  The definition `request` is to in `tenant_id`, read as `user`, and the
  scenario it gives under the tenant's masking.
  """
  @spec find(String.t(), term(), request()) :: {:ok, found()} | {:error, String.t()}
  def find(tenant_id, user, request) do
    url = DataMasker.mask_url_query(request.url || "", tenant_id)
    %URI{host: host, path: path, query: query} = URI.parse(url)
    masked_headers = Settings.get_mask_headers(tenant_id)

    exchange = %{
      method: request.method || "GET",
      path: if(path in [nil, ""], do: "/", else: path),
      query: query_pairs(query),
      headers: request.headers || [],
      body: DataMasker.mask_body(request.body, tenant_id),
      response:
        request.response &&
          Map.update(request.response, :body, nil, &DataMasker.mask_body(&1, tenant_id))
    }

    with {:ok, definitions} <- definitions(tenant_id, user),
         [_ | _] = covering <- Enum.filter(definitions, &covers?(&1, host)) do
      first_found(covering, exchange, masked_headers)
    else
      [] -> {:error, "No API definition covers #{host || "this host"}"}
      {:error, reason} -> {:error, reason}
    end
  end

  defp definitions(tenant_id, user) do
    case ApiDefinition.list_for_tenant(tenant_id, actor: user, tenant: tenant_id) do
      {:ok, definitions} ->
        {:ok, Enum.sort_by(definitions, & &1.name)}

      {:error, error} ->
        Logger.error(
          "#{@log} the API definitions of tenant #{tenant_id} could not be read: #{inspect(error)}"
        )

        {:error, "The API definitions could not be read"}
    end
  end

  defp covers?(_definition, nil), do: false

  defp covers?(definition, host) do
    case ApiDefinitions.hosts(definition) do
      {:ok, hosts} -> Enum.any?(hosts, &HostPattern.match?(&1, host))
      # Logged by `hosts/2`.
      _error -> false
    end
  end

  # The first definition (by name) with a scenario for the request, else
  # the first one's reason; one that does not compile is passed over.
  defp first_found(definitions, exchange, masked_headers) do
    definitions
    |> Enum.reduce_while(nil, fn definition, first_error ->
      case Listing.compile(definition) do
        nil ->
          {:cont, first_error}

        compiled ->
          case FromExchange.scenario(compiled, exchange, masked_headers) do
            {:ok, scenario} ->
              {:halt, {:ok, Map.put(scenario, :definition, definition)}}

            {:error, reason} ->
              {:cont, first_error || {:error, "#{definition.name}: #{reason}"}}
          end
      end
    end)
    |> case do
      # Every covering definition failed to compile (`Listing.compile/1`
      # logged each).
      nil ->
        names = Enum.map_join(definitions, ", ", & &1.name)
        {:error, "#{names}: the document does not compile, so no operation can be found"}

      result ->
        result
    end
  end

  defp query_pairs(nil), do: []

  defp query_pairs(query) do
    query |> URI.query_decoder() |> Enum.to_list()
  rescue
    # A malformed escape: no query to take, as no value of it could be read.
    ArgumentError ->
      Logger.warning("#{@log} a query that does not decode: #{inspect(query)}")
      []
  end
end
