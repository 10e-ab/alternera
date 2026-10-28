defmodule AlterneraProxy.Proxy.ResponseBodyLimit do
  @moduledoc """
  The bound on a response body that a request made by this node holds in
  memory.

  `InternalHttpClient` (probes, auth-profile token fetches) and
  `ReplayExecutor` read a whole response before anything looks at it, and
  how long the response is is the upstream's choice. Both accumulate the
  body through `append/2`, which refuses the chunk that takes the body past
  the limit; the caller ends the request with an error and closes the
  connection, so the rest is never read.

  The default limit is `Defaults.max_decompressed_body_bytes/0` (32 MiB),
  the bound the recording path already puts on a body held in memory. Both
  clients take `:max_body_bytes` to lower or raise it for one request.
  """

  alias AlterneraProxy.Settings.Defaults

  @type acc :: %{
          required(:body) => iodata(),
          required(:body_bytes) => non_neg_integer(),
          required(:max_body_bytes) => pos_integer(),
          optional(atom()) => term()
        }

  @doc "The default limit, in bytes."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: Defaults.max_decompressed_body_bytes()

  @doc """
  Adds an empty body and the limit to `acc`, the map a client collects its
  response in.
  """
  @spec new(map(), pos_integer()) :: acc()
  def new(acc, max_body_bytes) when is_map(acc) and is_integer(max_body_bytes) do
    Map.merge(acc, %{body: [], body_bytes: 0, max_body_bytes: max_body_bytes})
  end

  @doc """
  Appends a chunk. `{:error, {:body_too_large, limit}}` when the body would
  pass the limit with it.
  """
  @spec append(acc(), binary()) :: {:ok, acc()} | {:error, {:body_too_large, pos_integer()}}
  def append(%{body_bytes: bytes, max_body_bytes: max} = acc, data) when is_binary(data) do
    bytes = bytes + byte_size(data)

    if bytes > max do
      {:error, {:body_too_large, max}}
    else
      # O(1) iodata APPEND that preserves chunk order: `[acc.body | data]`
      # nests the existing iodata as the head with the new binary as the
      # (improper) tail — valid iodata, flattened once by the caller.
      # NOT `[data | acc.body]`, which would yield the body reversed.
      {:ok, %{acc | body: [acc.body | data], body_bytes: bytes}}
    end
  end

  @doc "The refusal as a sentence for an error message."
  @spec format({:body_too_large, pos_integer()}) :: String.t()
  def format({:body_too_large, max}) do
    "the response body is larger than #{size_text(max)} and was not read further"
  end

  defp size_text(bytes) when rem(bytes, 1_048_576) == 0, do: "#{div(bytes, 1_048_576)} MiB"
  defp size_text(bytes), do: "#{bytes} bytes"
end
