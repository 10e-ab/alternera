defmodule Alternera.Pipelines.ApiExamples.SaveAs do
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

  alias Alternera.BodyStorage
  alias Alternera.DataMasker
  alias Alternera.HostPattern
  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Pipelines.ApiDefinitions
  alias Alternera.Pipelines.ApiExamples.FromExchange
  alias Alternera.Pipelines.ApiExamples.Listing
  alias Alternera.Settings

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
    {host, exchange} = masked(tenant_id, request)
    masked_headers = Settings.get_mask_headers(tenant_id)

    with {:ok, definitions} <- definitions(tenant_id, user),
         [_ | _] = covering <- Enum.filter(definitions, &covers?(&1, host)) do
      first_found(covering, exchange, masked_headers)
    else
      [] -> {:error, "No API definition covers #{host || "this host"}"}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  The scenario `request` gives under `compiled`, a definition of
  `tenant_id` the caller has chosen (`ApiExamples.FromTraffic`), under
  the tenant's masking as `find/3`'s. `masked_headers` is the tenant's
  (`Settings.get_mask_headers/1`), read once by a caller of many.
  """
  @spec scenario(String.t(), map(), request(), [String.t()]) ::
          {:ok, FromExchange.scenario()} | {:error, String.t()}
  def scenario(tenant_id, compiled, request, masked_headers) do
    {_host, exchange} = masked(tenant_id, request)
    FromExchange.scenario(compiled, exchange, masked_headers)
  end

  @doc """
  The request with its response that `find/3` takes, from a recorded
  exchange (`Proxy.HttpExchange`, read raw). A body the recording cut
  (`*_is_truncated`, a capture that failed) is not taken: an example of
  half a body would read as the whole one. Nor is a stored file larger
  than the tenant inspects (`Settings.get_body_inspect_max_bytes/1`),
  measured before it is read, since its recorded size is not always
  filled in.
  """
  @spec request_of(map()) :: request()
  def request_of(exchange) do
    %{
      method: exchange.method,
      url: exchange.url,
      headers: pairs(exchange.request_headers),
      body: whole(exchange, :request),
      response:
        exchange.status_code &&
          %{
            status: exchange.status_code,
            headers: pairs(exchange.response_headers),
            body: whole(exchange, :response)
          }
    }
  end

  defp whole(exchange, side) do
    cut? =
      Map.get(exchange, field(side, :is_truncated)) == true or
        Map.get(exchange, field(side, :storage_type)) == :capture_failed

    if cut?, do: nil, else: stored_body(exchange, side)
  end

  # A side's stored-body fields, looked up rather than built as atoms.
  @fields %{
    request: %{
      is_truncated: :request_is_truncated,
      storage_type: :request_storage_type,
      text_body: :request_text_body,
      binary_body: :request_binary_body,
      body_file_path: :request_body_file_path
    },
    response: %{
      is_truncated: :response_is_truncated,
      storage_type: :response_storage_type,
      text_body: :response_text_body,
      binary_body: :response_binary_body,
      body_file_path: :response_body_file_path
    }
  }

  defp field(side, name), do: @fields |> Map.fetch!(side) |> Map.fetch!(name)

  defp max_bytes(exchange), do: Settings.get_body_inspect_max_bytes(exchange.tenant_id)

  # The body as stored: inline text or bytes, or a file (read; a failure
  # logged and taken as no body).
  defp stored_body(exchange, side) do
    inline =
      Map.get(exchange, field(side, :text_body)) || Map.get(exchange, field(side, :binary_body))

    path = Map.get(exchange, field(side, :body_file_path))

    cond do
      is_binary(inline) ->
        inline

      is_binary(path) and too_large?(path, max_bytes(exchange)) ->
        Logger.info("#{@log} the #{side} body file #{path} is larger than the tenant inspects")
        nil

      is_binary(path) ->
        case BodyStorage.retrieve_body(%{storage_type: :file, file_path: path}) do
          {:ok, content} ->
            content

          {:error, reason} ->
            Logger.warning(
              "#{@log} the #{side} body file #{path} could not be read: #{inspect(reason)}"
            )

            nil
        end

      true ->
        nil
    end
  end

  # Measured before it is read; one that cannot be measured is left to
  # `BodyStorage.retrieve_body/1`, which says why it cannot be read.
  defp too_large?(path, max_bytes) do
    case File.stat(path) do
      {:ok, %File.Stat{size: size}} -> size > max_bytes
      {:error, _reason} -> false
    end
  end

  # Recorded headers are a map of a name to a value or a list of values.
  defp pairs(%{} = headers) do
    for {name, values} <- headers, value <- List.wrap(values), is_binary(value), do: {name, value}
  end

  defp pairs(_headers), do: []

  # The request's host, and the request as `FromExchange` takes it, its
  # query and bodies masked with the tenant's settings.
  defp masked(tenant_id, request) do
    url = DataMasker.mask_url_query(request.url || "", tenant_id)
    %URI{host: host, path: path, query: query} = URI.parse(url)

    {host,
     %{
       method: request.method || "GET",
       path: if(path in [nil, ""], do: "/", else: path),
       query: query_pairs(query),
       headers: request.headers || [],
       body: DataMasker.mask_body(request.body, tenant_id),
       response:
         request.response &&
           Map.update(request.response, :body, nil, &DataMasker.mask_body(&1, tenant_id))
     }}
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
      Logger.warning("#{@log} a query of #{byte_size(query)} bytes does not decode")
      []
  end
end
