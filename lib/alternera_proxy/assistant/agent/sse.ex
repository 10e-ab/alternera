defmodule AlterneraProxy.Assistant.Agent.Sse do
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
  dialed at a checked address and named through
  `connect_options: [hostname: ...]` (`Assistant.Backends.api_config/2`).
  """

  require Logger

  # A turn's model call streams, so the wait is for the next chunk, not the
  # whole answer.
  @receive_timeout_ms 10 * 60_000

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
    into = fn {:data, chunk}, {req, resp} ->
      resp =
        if resp.status in 200..299 do
          state = Req.Response.get_private(resp, :sse, %{buffer: "", acc: acc})
          {buffer, acc} = feed(state.buffer, chunk, state.acc, handle)
          Req.Response.put_private(resp, :sse, %{buffer: buffer, acc: acc})
        else
          Req.Response.update_private(resp, :error_body, cap(chunk), &cap(&1 <> chunk))
        end

      {:cont, {req, resp}}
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
           ] ++ req_options
         ) do
      {:ok, %Req.Response{status: status} = resp} when status in 200..299 ->
        %{buffer: buffer, acc: acc} =
          Req.Response.get_private(resp, :sse, %{buffer: "", acc: acc})

        {_rest, acc} = feed(buffer, "\n\n", acc, handle)
        {:ok, acc}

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

  @doc """
  GETs a provider's model list (`{"data": [{"id": ...}, ...]}`, the shape
  both the Anthropic and the OpenAI-compatible APIs answer) and returns the
  ids in the provider's order. No redirect is followed, as for `post/6`.
  `opts`: `:params` (the query) and `:req_options`, as for `post/6`.
  """
  @spec get_model_ids(String.t(), [{String.t(), String.t()}], keyword()) ::
          {:ok, [String.t()]} | {:error, term()}
  def get_model_ids(url, headers, opts) do
    case Req.get(
           url,
           [
             headers: headers,
             params: Keyword.get(opts, :params, []),
             retry: false,
             redirect: false,
             receive_timeout: 15_000
           ] ++ Keyword.get(opts, :req_options, [])
         ) do
      {:ok, %Req.Response{status: 200, body: %{"data" => models}}} when is_list(models) ->
        {:ok, for(%{"id" => id} <- models, is_binary(id), do: id)}

      {:ok, %Req.Response{status: status, body: body}} ->
        body = if is_binary(body), do: body, else: inspect(body)

        Logger.error(
          "[Assistant] model list answered HTTP #{status}: #{String.slice(body, 0, 500)}"
        )

        {:error, {:http, status, cap(body)}}

      {:error, error} ->
        Logger.error("[Assistant] model list not reached: #{inspect(error)}")
        {:error, {:unreachable, error}}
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
