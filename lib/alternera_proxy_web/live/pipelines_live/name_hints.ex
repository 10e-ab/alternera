defmodule AlterneraProxyWeb.PipelinesLive.NameHints do
  @moduledoc """
  The header and query parameter names of a pipeline's source exchange,
  each with its recorded value masked for the viewer, offered by the
  Rewrite step editor (`Plugins.TransformEditor`): the names as completions, the
  value as a placeholder once a row names one of them.

  `request_headers` are the headers as the client sent them (the exchange's
  `OriginalRequest` when a pipeline changed the request, its
  `request_headers` otherwise), `response_headers` the recorded response
  headers and `query` the query parameters of the URL the client asked
  for. Names are kept exactly as recorded, case included; each list is
  sorted by name, ignoring case. The values go through the shared masking
  code the preview uses (`DataMasker.shown_headers/3`,
  `shown_query_params/3`): redacted as the tenant's recording redacts them
  and masked by the tenant's lists for every viewer, one who may see
  unmasked values too, so a masked value never reaches the page as a
  placeholder.
  """
  require Logger

  alias AlterneraProxy.DataMasker
  alias AlterneraProxy.Proxy.OriginalRequest

  @type entries :: [{String.t(), String.t()}]
  @type t :: %{request_headers: entries(), response_headers: entries(), query: entries()}

  @doc "No exchange, no names."
  @spec none() :: t()
  def none, do: %{request_headers: [], response_headers: [], query: []}

  @doc """
  The names of the exchange `PreviewPanel.load_exchange/3` answered, masked
  for `user` in `tenant_id`; `none/0` for an exchange that could not be read.
  """
  @spec of_exchange(term(), term(), String.t() | nil) :: t()
  def of_exchange({:ok, exchange}, _user, tenant_id) do
    # Masked for every viewer: a hint is no place to reveal a value.
    scope = tenant_id
    original = OriginalRequest.of_exchange(exchange)

    request_headers =
      case original do
        %{headers: headers} when is_map(headers) -> headers
        _ -> Map.get(exchange, :request_headers)
      end

    url =
      case original do
        %{url: url} when is_binary(url) -> url
        _ -> Map.get(exchange, :url)
      end

    %{
      request_headers:
        request_headers |> texts() |> DataMasker.shown_headers(tenant_id, scope) |> sorted(),
      response_headers:
        exchange
        |> Map.get(:response_headers)
        |> texts()
        |> DataMasker.shown_headers(tenant_id, scope)
        |> sorted(),
      query:
        exchange
        |> query_params(url)
        |> texts()
        |> DataMasker.shown_query_params(tenant_id, scope)
        |> sorted()
    }
  end

  def of_exchange(_state, _user, _tenant_id), do: none()

  # The query parameters of the URL the client asked for; the recorded
  # `query_params` when the URL has none or its query does not decode.
  defp query_params(exchange, url) when is_binary(url) do
    case URI.parse(url) do
      %URI{query: query} when is_binary(query) and query != "" ->
        try do
          URI.decode_query(query)
        rescue
          error in ArgumentError ->
            Logger.warning(
              "Pipeline editor: the query of exchange #{inspect(Map.get(exchange, :id))} " <>
                "does not decode (#{Exception.message(error)}); offering its recorded " <>
                "query parameters instead"
            )

            Map.get(exchange, :query_params)
        end

      _ ->
        Map.get(exchange, :query_params)
    end
  end

  defp query_params(exchange, _url), do: Map.get(exchange, :query_params)

  # Names and values as text: a repeated header recorded as a list reads as
  # the values joined, as a client sends them on one line.
  defp texts(map) when is_map(map) do
    Map.new(map, fn {name, value} -> {to_string(name), text(value)} end)
  end

  defp texts(_other), do: %{}

  defp text(value) when is_binary(value), do: value
  defp text(values) when is_list(values), do: Enum.map_join(values, ", ", &text/1)
  defp text(nil), do: ""
  defp text(value) when is_number(value) or is_atom(value), do: to_string(value)
  defp text(value), do: inspect(value)

  defp sorted(map), do: Enum.sort_by(map, fn {name, _value} -> {String.downcase(name), name} end)
end
