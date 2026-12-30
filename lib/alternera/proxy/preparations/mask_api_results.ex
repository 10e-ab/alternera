defmodule Alternera.Proxy.Preparations.MaskApiResults do
  @moduledoc """
  Masks recorded HTTP exchanges, WebSocket sessions and WebSocket messages
  loaded by a JSON:API read, per `Alternera.MaskingAccess`.

  Masking is a display-time filter: what is stored is the raw recorded
  value. The web UI, the replay modal, the recorder and the MCP tools all
  read the resources' primary `:read` action directly and either mask for
  display themselves or need the raw bytes outright (replay, the recorder).
  A public JSON:API consumer has none of those callers' context, so the
  substitution has to happen here instead — attach this preparation ONLY to
  the API-only read actions (`:api_read`, `:api_get`), never to `:read`,
  or the web UI and replay would receive already-masked data and could never
  show or replay the real values even to a viewer who is allowed to.
  """

  use Ash.Resource.Preparation

  alias Alternera.DataMasker
  alias Alternera.MaskingAccess
  alias Alternera.Proxy.CorrelationHeader
  alias Alternera.Proxy.HttpExchange
  alias Alternera.Proxy.WebSocketMessage
  alias Alternera.Proxy.WebSocketSession

  @impl true
  def prepare(query, _opts, context) do
    tenant_id = context.tenant || query.tenant || query.to_tenant

    Ash.Query.after_action(query, fn _query, records ->
      scope = MaskingAccess.scope(context.actor, tenant_id)
      {:ok, Enum.map(records, &mask_record(&1, scope))}
    end)
  end

  defp mask_record(%HttpExchange{} = exchange, scope) do
    exchange
    # First: it is compared with the request headers as recorded.
    |> mask_field(
      :correlation_id,
      &CorrelationHeader.mask(
        &1,
        exchange.request_headers,
        DataMasker.mask_headers(exchange.request_headers, scope)
      )
    )
    |> mask_field(:request_headers, &DataMasker.mask_headers(&1, scope))
    |> mask_field(:response_headers, &DataMasker.mask_headers(&1, scope))
    # Trailers are private attributes today, which the JSON:API does not
    # serve; masked all the same, by the header list as the screen does, so
    # that making them public cannot open a hole.
    |> mask_field(:request_trailing_headers, &DataMasker.mask_headers(&1, scope))
    |> mask_field(:response_trailing_headers, &DataMasker.mask_headers(&1, scope))
    |> mask_field(:query_params, &DataMasker.mask_query_params(&1, scope))
    |> mask_field(:url, &DataMasker.mask_url_query(&1, scope))
    |> mask_field(:forwarded_url, &DataMasker.mask_url_query(&1, scope))
    |> mask_field(:request_text_body, &DataMasker.mask_body(&1, scope))
    |> mask_field(:response_text_body, &DataMasker.mask_body(&1, scope))
    |> mask_field(:original_request, &mask_original_request(&1, scope))
    # The forwarding headers a reverse site dropped: private today, masked
    # all the same, as the trailers are.
    |> mask_field(:dropped_request_headers, &DataMasker.mask_headers(&1, scope))
    |> mask_field(:original_response, &mask_original_response(&1, scope))
  end

  defp mask_record(%WebSocketMessage{} = message, scope) do
    message
    |> mask_field(:payload_preview, &DataMasker.mask_body(&1, scope))
    |> mask_field(:payload_text, &DataMasker.mask_body(&1, scope))
    # Private today, masked all the same, as the trailers are.
    |> mask_field(:payload_binary, &DataMasker.mask_body(&1, scope))
  end

  defp mask_record(%WebSocketSession{} = session, scope) do
    session
    |> mask_field(:headers, &DataMasker.mask_headers(&1, scope))
    |> mask_field(:query_params, &DataMasker.mask_query_params(&1, scope))
    |> mask_field(:upstream_url, &DataMasker.mask_url_query(&1, scope))
  end

  defp mask_record(other, _scope), do: other

  # The head as the client sent it (`Proxy.OriginalRequest`): its headers
  # and URL query masked as the recorded ones are.
  defp mask_original_request(%{} = original, scope) do
    original
    |> Map.update("headers", %{}, &DataMasker.mask_headers(&1, scope))
    |> Map.update("url", nil, &DataMasker.mask_url_query(&1, scope))
  end

  # The response headers as the upstream sent them (`Proxy.OriginalResponse`),
  # masked as the recorded ones are.
  defp mask_original_response(%{} = original, scope),
    do: Map.update(original, "headers", %{}, &DataMasker.mask_headers(&1, scope))

  # `%Ash.NotLoaded{}` (a field excluded by a `fields[...]` JSON:API param) is
  # a struct, so it is neither the binary nor the plain-map branch below and
  # passes through unchanged rather than being fed to a masker that expects
  # a real value.
  defp mask_field(record, field, fun) do
    case Map.get(record, field) do
      value when is_binary(value) -> Map.put(record, field, fun.(value))
      %{} = value when not is_struct(value) -> Map.put(record, field, fun.(value))
      _ -> record
    end
  end
end
