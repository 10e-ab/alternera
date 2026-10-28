defmodule AlterneraProxy.Proxy.OriginalResponse do
  @moduledoc """
  The response head as the upstream sent it, kept on an exchange whose
  response headers a pipeline changed (`http_exchanges.original_response`).

  An exchange records its response headers as the client got them, after
  the pipelines' response steps ran. For a response a step changed, the
  codecs (`H1PoolForwarder`, `H2HolderCodec`, the H1-to-H2 bridge) put the
  headers they handed to the steps into the pipeline meta;
  `Streaming.Recording` redacts them as it redacts the recorded ones and the
  recorder stores them. A response no step changed has none: its recorded
  head is the original. The status is kept when it differs from the one
  recorded: a response step wrote it (`response_status`), or a pipeline
  answered in place of the upstream (`Streaming.LocalAnswer`).

  The response body needs no counterpart: the response body columns keep
  the body as the upstream sent it, and a rewritten one is kept apart in
  `rewritten_bodies`.

  Stored as `%{"headers" => %{name => value}}`, with `"status"` when kept. `Pipelines.Preview` runs the
  response phase on it, so a pipeline is previewed on the response before
  the pipelines rather than on top of their own effect, and the exchange's
  pipeline executions show the header values before and after.
  """

  @type t :: %{
          required(:headers) => [{String.t(), String.t()}] | map(),
          optional(:status) => 100..599
        }

  @doc """
  The original head for the pipeline meta, `nil` when the steps left the
  headers as they were.
  """
  @spec changed(list(), list()) :: t() | nil
  def changed(before_headers, after_headers) when before_headers == after_headers, do: nil
  def changed(before_headers, _after_headers), do: %{headers: before_headers}

  @doc "The stored form: string keys, the headers passed through `redact`."
  @spec for_storage(t() | nil, (term() -> map())) :: map() | nil
  def for_storage(nil, _redact), do: nil

  def for_storage(%{headers: headers, status: status}, redact) when is_integer(status),
    do: %{"headers" => redact.(headers), "status" => status}

  def for_storage(%{headers: headers}, redact), do: %{"headers" => redact.(headers)}

  @doc """
  The original head of a response a pipeline answered in place of: its
  headers and status, whatever the answer holds.
  """
  @spec replaced(list(), 100..599 | nil) :: t()
  def replaced(headers, status) when is_integer(status), do: %{headers: headers, status: status}
  def replaced(headers, _status), do: %{headers: headers}

  @doc """
  The original response headers of a recorded exchange, `nil` when it has
  none (no step changed them, or it was recorded before this column).
  """
  @spec headers_of_exchange(map()) :: map() | nil
  def headers_of_exchange(exchange) do
    case Map.get(exchange, :original_response) do
      %{} = stored when map_size(stored) > 0 -> stored["headers"] || stored[:headers] || %{}
      _ -> nil
    end
  end
end
