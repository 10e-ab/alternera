defmodule Alternera.Assistant.Agent.Sse do
  @moduledoc """
  A streamed model API call (`Agent.AnthropicApi`, `Agent.OpenaiApi`):
  POSTs `body` as JSON and folds each Server-Sent Event of the answer into
  an accumulator with `handle`, as it arrives.

  `handle.(event, data, acc)` gets the event's `event:` name (nil when the
  stream sends none) and its decoded `data:` JSON (or the raw string when
  it is not JSON, such as OpenAI's `[DONE]`), and returns the new
  accumulator. A non-2xx answer is not read as events: its body, up to
  4096 bytes, is returned as `{:error, {:http, status, body}}`. Redirects
  are not followed, so the key never goes to another host.

  `req_options` are added to the request's own: a tenant's model server is
  dialed at a checked address and named with `server_name: name`
  (`Assistant.Backends.api_config/2`), over a connection of the call's own
  (`Agent.PinnedCall`).
  With `alternera_record: tenant_id` (`Assistant.Recording.route/2`) the
  call goes through the proxy's forward door instead
  (`Proxy.InternalHttpClient.stream/7`), attributed to that tenant and
  marked as the assistant's own (`Alternera.AssistantTraffic`), and
  is recorded there as an exchange.

  An answer is read up to a bound, since a tenant chooses the server and
  the memory is the node's: one event, the whole stream, and a model list
  each have a most, past which the call ends in `{:error, {:too_large,
  bytes}}`. No compressed answer is asked for or unpacked.
  """

  require Logger

  alias Alternera.Assistant.Agent.PinnedCall
  alias Alternera.Proxy.InternalHttpClient

  # A turn's model call streams, so the wait is for the next chunk, not the
  # whole answer.
  @receive_timeout_ms 10 * 60_000

  # Through the proxy (`post/6` with `alternera_record`): the wait for the
  # connection. The answer's head waits `@receive_timeout_ms`, as each
  # chunk does.
  @connect_timeout_ms 60_000

  # One event with no end yet. A real one is a few hundred bytes; a server
  # that sends a tool call's arguments as one event may need far more.
  @max_event_bytes 4 * 1024 * 1024

  # A whole streamed answer: some 400 bytes an output token at most, for
  # more tokens than any model answers with in a turn.
  @max_stream_bytes 128 * 1024 * 1024

  # A provider's model list, and how long it may take in all: the settings
  # page waits for it.
  @max_list_bytes 8 * 1024 * 1024
  @list_timeout_ms 30_000

  @spec post(
          String.t(),
          [{String.t(), String.t()}],
          map(),
          acc,
          (String.t() | nil, term(), acc -> acc),
          keyword()
        ) ::
          {:ok, acc} | {:error, term()}
        when acc: term()
  def post(url, headers, body, acc, handle, req_options \\ []) do
    case Keyword.pop(req_options, :alternera_record) do
      {tenant_id, _rest} when is_binary(tenant_id) ->
        post_through_proxy(url, headers, body, acc, handle, tenant_id)

      {_none, req_options} ->
        post_direct(url, headers, body, acc, handle, req_options)
    end
  end

  defp post_direct(url, headers, body, acc, handle, req_options) do
    into = fn {:data, chunk}, {req, resp} ->
      resp =
        if resp.status in 200..299 do
          state = Req.Response.get_private(resp, :sse, new_state(acc))
          Req.Response.put_private(resp, :sse, fed(state, chunk, handle))
        else
          Req.Response.update_private(resp, :error_body, cap(chunk), &cap(&1 <> chunk))
        end

      case Req.Response.get_private(resp, :sse) do
        %{too_large: bytes} when is_integer(bytes) -> {:halt, {req, resp}}
        _state -> {:cont, {req, resp}}
      end
    end

    case Req.post(
           url,
           [
             json: body,
             headers: headers,
             into: into,
             retry: false,
             # A redirect could carry the key to another host.
             redirect: false,
             receive_timeout: @receive_timeout_ms
           ] ++ dialed(req_options)
         ) do
      {:ok, %Req.Response{status: status} = resp} when status in 200..299 ->
        resp |> Req.Response.get_private(:sse, new_state(acc)) |> finish(handle)

      {:ok, %Req.Response{status: status} = resp} ->
        body = Req.Response.get_private(resp, :error_body, "")

        Logger.error(
          "[Assistant] model API answered HTTP #{status}: #{String.slice(body, 0, 500)}"
        )

        {:error, {:http, status, body}}

      {:error, error} ->
        Logger.error("[Assistant] model API not reached: #{inspect(error)}")
        {:error, {:unreachable, error}}
    end
  end

  # The call recorded as an exchange of `tenant_id`
  # (`Assistant.Recording`): sent through the proxy's forward door on an
  # internal token that marks it as the assistant's own
  # (`Alternera.AssistantTraffic`), read as it streams back. Answers as
  # `post_direct/6` does.
  defp post_through_proxy(url, headers, body, acc, handle, tenant_id) do
    headers = [{"content-type", "application/json"} | headers]

    handle_chunk = fn
      status, chunk, state when status in 200..299 ->
        case fed(state, chunk, handle) do
          %{too_large: bytes} when is_integer(bytes) -> {:halt, {:too_large, bytes}}
          state -> state
        end

      _status, chunk, state ->
        %{state | error_body: cap(state.error_body <> chunk)}
    end

    state = acc |> new_state() |> Map.put(:error_body, "")

    case InternalHttpClient.stream("POST", url, headers, Jason.encode!(body), state, handle_chunk,
           tenant_id: tenant_id,
           assistant_traffic: true,
           timeout: @connect_timeout_ms,
           receive_timeout: @receive_timeout_ms
         ) do
      {:ok, status, _headers, state} when status in 200..299 ->
        finish(state, handle)

      {:ok, status, _headers, %{error_body: body}} ->
        Logger.error(
          "[Assistant] model API answered HTTP #{status} through the proxy: " <>
            String.slice(body, 0, 500)
        )

        {:error, {:http, status, body}}

      {:error, {:response_failed, {:too_large, bytes}}} ->
        too_large(bytes)

      {:error, error} ->
        Logger.error(
          "[Assistant] model API not reached through the proxy: " <>
            InternalHttpClient.format_error(error)
        )

        {:error, {:unreachable, error}}
    end
  end

  defp new_state(acc), do: %{buffer: "", acc: acc, total: 0, too_large: nil}

  # A chunk more of the stream, or the bound it passed.
  defp fed(%{total: total} = state, chunk, handle) do
    total = total + byte_size(chunk)

    if total > @max_stream_bytes do
      %{state | too_large: @max_stream_bytes}
    else
      {buffer, acc} = feed(state.buffer, chunk, state.acc, handle)
      too_large = if byte_size(buffer) > @max_event_bytes, do: @max_event_bytes
      %{state | buffer: buffer, acc: acc, total: total, too_large: too_large}
    end
  end

  defp finish(%{too_large: bytes}, _handle) when is_integer(bytes), do: too_large(bytes)

  defp finish(%{buffer: buffer, acc: acc}, handle) do
    {_rest, acc} = feed(buffer, "\n\n", acc, handle)
    {:ok, acc}
  end

  defp too_large(bytes) do
    Logger.error("[Assistant] model API answer given up on: more than #{bytes} bytes")
    {:error, {:too_large, bytes}}
  end

  # `:server_name` as the adapter that dials the URL's address by it.
  defp dialed(req_options) do
    case Keyword.pop(req_options, :server_name) do
      {nil, req_options} -> req_options
      {name, req_options} -> PinnedCall.options(name) ++ req_options
    end
  end

  @doc """
  GETs a provider's model list (`{"data": [{"id": ...}, ...]}`, the shape
  both the Anthropic and the OpenAI-compatible APIs answer) and returns the
  ids in the provider's order. No redirect is followed, as for `post/6`.
  `opts`: `:params` (the query) and `:req_options`, as for `post/6`.
  """
  @spec get_model_ids(String.t(), [{String.t(), String.t()}], keyword()) ::
          {:ok, [String.t()]} | {:error, term()}
  def get_model_ids(url, headers, opts) do
    deadline = System.monotonic_time(:millisecond) + @list_timeout_ms

    into = fn {:data, chunk}, {req, resp} ->
      body = resp.body <> chunk

      cond do
        byte_size(body) > @max_list_bytes ->
          {:halt, {req, Req.Response.put_private(resp, :gave_up, {:too_large, @max_list_bytes})}}

        System.monotonic_time(:millisecond) > deadline ->
          timeout = {:unreachable, Req.TransportError.exception(reason: :timeout)}
          {:halt, {req, Req.Response.put_private(resp, :gave_up, timeout)}}

        true ->
          {:cont, {req, %{resp | body: body}}}
      end
    end

    case Req.get(
           url,
           [
             headers: headers,
             params: Keyword.get(opts, :params, []),
             retry: false,
             redirect: false,
             into: into,
             # Read as it comes, bounded, and decoded in `listed/1`.
             decode_body: false,
             receive_timeout: 15_000
           ] ++ dialed(Keyword.get(opts, :req_options, []))
         ) do
      {:ok, %Req.Response{private: %{gave_up: reason}}} ->
        Logger.error("[Assistant] model list given up on: #{inspect(reason)}")
        {:error, reason}

      {:ok, %Req.Response{} = resp} ->
        listed(resp)

      {:error, error} ->
        Logger.error("[Assistant] model list not reached: #{inspect(error)}")
        {:error, {:unreachable, error}}
    end
  end

  defp listed(%Req.Response{status: status, body: body}) do
    with 200 <- status,
         {:ok, %{"data" => models}} when is_list(models) <- Jason.decode(body) do
      {:ok, for(%{"id" => id} <- models, is_binary(id), do: id)}
    else
      _not_a_list ->
        Logger.error(
          "[Assistant] model list answered HTTP #{status}: #{String.slice(body, 0, 500)}"
        )

        {:error, {:http, status, cap(body)}}
    end
  end

  # An error answer is kept only as far as a message needs.
  @error_body_max 4096

  defp cap(body) when byte_size(body) > @error_body_max,
    do: binary_part(body, 0, @error_body_max)

  defp cap(body), do: body

  # Complete events end with a blank line; what follows the last one waits
  # for the next chunk.
  # A chunk with no line end cannot complete an event: it is only added, so
  # a long event is not scanned again for every chunk of it.
  defp feed(buffer, chunk, acc, handle) do
    if String.contains?(chunk, "\n"),
      do: split_events(buffer <> chunk, acc, handle),
      else: {buffer <> chunk, acc}
  end

  defp split_events(buffer, acc, handle) do
    parts = String.split(buffer, ~r/\r?\n\r?\n/)
    {complete, [rest]} = Enum.split(parts, -1)

    acc =
      Enum.reduce(complete, acc, fn raw, acc ->
        case parse_event(raw) do
          nil -> acc
          {event, data} -> handle.(event, data, acc)
        end
      end)

    {rest, acc}
  end

  defp parse_event(raw) do
    lines = String.split(raw, ~r/\r?\n/)

    event =
      Enum.find_value(lines, fn
        "event: " <> name -> String.trim(name)
        "event:" <> name -> String.trim(name)
        _ -> nil
      end)

    data =
      lines
      |> Enum.flat_map(fn
        "data: " <> data -> [data]
        "data:" <> data -> [data]
        _ -> []
      end)
      |> Enum.join("\n")

    if data == "" do
      nil
    else
      case Jason.decode(data) do
        {:ok, decoded} -> {event, decoded}
        {:error, _error} -> {event, data}
      end
    end
  end
end
