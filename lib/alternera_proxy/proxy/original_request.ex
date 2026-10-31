defmodule AlterneraProxy.Proxy.OriginalRequest do
  @moduledoc """
  The request head as the client sent it, kept on an exchange whose head a
  pipeline changed (`http_exchanges.original_request`).

  An exchange records its request method and headers as they were
  forwarded, after the pipelines ran, but its `url` and `Host` header as the
  client sent them (recording and mock matching use the client's address),
  and its request body as the client sent it (a rewritten body is kept
  apart, in `rewritten_bodies`). Where a request was sent is therefore not
  on the exchange: the pipeline executions' `transformed_url` and the
  upstream connection carry it. For a request the pipelines
  changed, the codecs (`H1PoolForwarder`, `H2HolderCodec`) put the engine's
  input, which is the head before any step ran, into the pipeline meta;
  `Streaming.Recording` redacts its headers as it redacts the forwarded
  ones and the recorder stores it. A request no pipeline changed has none:
  its recorded head is the original.

  Stored as `%{"method" => …, "url" => …, "headers" => %{name => value}}`.
  `Pipelines.Preview` starts from it, so a pipeline is previewed on the
  request before the pipelines rather than on top of their own effect.
  """

  @type t :: %{method: String.t(), url: String.t(), headers: map()}

  @doc "The original head out of the engine's input request (`build_pipeline_request/2`)."
  @spec from_pipeline_request(map()) :: t()
  def from_pipeline_request(request) do
    %{
      method: request |> Map.get(:method) |> to_string(),
      url: Map.get(request, :url),
      headers: Map.get(request, :headers) || %{}
    }
  end

  @doc "The stored form: string keys, the headers passed through `redact`."
  @spec for_storage(t() | nil, (map() -> map())) :: map() | nil
  def for_storage(nil, _redact), do: nil

  def for_storage(%{method: method, url: url, headers: headers}, redact) do
    %{"method" => method, "url" => url, "headers" => redact.(headers)}
  end

  @doc """
  The original head of a recorded exchange, `nil` when it has none (no
  pipeline changed the request, or it was recorded before this column).
  """
  @spec of_exchange(map()) :: t() | nil
  def of_exchange(exchange) do
    case Map.get(exchange, :original_request) do
      %{} = stored when map_size(stored) > 0 ->
        %{
          method: stored["method"] || stored[:method],
          url: stored["url"] || stored[:url],
          headers: stored["headers"] || stored[:headers] || %{}
        }

      _ ->
        nil
    end
  end

  @doc """
  The head as the client sent it: `of_exchange/1`, or the exchange's
  recorded head, which then is the original.
  """
  @spec head_of_exchange(map()) :: map()
  def head_of_exchange(exchange) do
    of_exchange(exchange) ||
      %{
        method: Map.get(exchange, :method),
        url: Map.get(exchange, :url),
        headers: Map.get(exchange, :request_headers)
      }
  end
end
