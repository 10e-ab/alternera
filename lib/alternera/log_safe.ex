defmodule Alternera.LogSafe do
  @moduledoc """
  What a log line may say of a request, a crash or a process.

  The logs are neither masked nor redacted, and are kept and shipped apart
  from the recorded traffic. So a line names a URL without its query string
  (`url/1`), a stacktrace names a call without its arguments
  (`stacktrace/1`, `crash/3`), and a server that holds a credential gives a
  crash report without it (`status/2`, from its `format_status/1`).

  An exception's own message is kept: it says what went wrong, and may quote
  the term that did not match.
  """

  @redacted "[REDACTED]"

  @doc """
  A URL or a request target without its query string and fragment; `?…`
  says that there was one.

      iex> Alternera.LogSafe.url("https://example.com/cb?token=s3cret")
      "https://example.com/cb?…"
      iex> Alternera.LogSafe.url("/a")
      "/a"

  A request target as `:erlang.decode_packet/3` and a socket in an HTTP
  packet mode give it is taken too, and is not a string:

      iex> Alternera.LogSafe.url({:abs_path, "/a?token=s3cret"})
      "/a?…"
  """
  @spec url(term()) :: String.t()
  def url(url) when is_binary(url) do
    case :binary.split(url, ["?", "#"]) do
      [whole] -> whole
      [path, _rest] -> path <> "?…"
    end
  end

  def url({:abs_path, path}), do: url(path)
  def url({:absoluteURI, _scheme, _host, _port, path}), do: url(path)
  def url(_other), do: "-"

  @doc "A stacktrace as text, each call by its arity in place of its arguments."
  @spec stacktrace(Exception.stacktrace()) :: String.t()
  def stacktrace(stacktrace),
    do: stacktrace |> without_arguments() |> Exception.format_stacktrace()

  @doc "`Exception.format/3` without the arguments of the calls."
  @spec crash(Exception.kind(), term(), Exception.stacktrace()) :: String.t()
  def crash(kind, reason, stacktrace),
    do: Exception.format(kind, reason, without_arguments(stacktrace))

  @doc "The frames of a stacktrace, each call by its arity in place of its arguments."
  @spec without_arguments(term()) :: term()
  def without_arguments(stacktrace) when is_list(stacktrace) do
    Enum.map(stacktrace, fn
      {module, function, args, location} when is_list(args) ->
        {module, function, length(args), location}

      {function, args, location} when is_function(function) and is_list(args) ->
        {function, length(args), location}

      frame ->
        frame
    end)
  end

  def without_arguments(other), do: other

  @doc """
  The status map of `c:GenServer.format_status/1` for a server whose state
  or messages hold a credential: the state as `state_fun` leaves it, a
  message by its first element, the exit reason's stacktrace without
  arguments, and no `:sys` log.
  """
  @spec status(map(), (term() -> term())) :: map()
  def status(status, state_fun) when is_function(state_fun, 1) do
    Map.new(status, fn
      {:state, state} -> {:state, state_fun.(state)}
      {:message, message} -> {:message, message_name(message)}
      {:reason, {reason, [_ | _] = stack}} -> {:reason, {reason, without_arguments(stack)}}
      {:log, _events} -> {:log, []}
      other -> other
    end)
  end

  @doc "What stands in a status for a value that is not shown."
  @spec redacted() :: String.t()
  def redacted, do: @redacted

  defp message_name({:"$gen_call", _from, message}), do: message_name(message)
  defp message_name({:"$gen_cast", message}), do: message_name(message)

  defp message_name(message) when is_tuple(message) and tuple_size(message) > 0 do
    case elem(message, 0) do
      name when is_atom(name) -> {name, @redacted}
      _other -> @redacted
    end
  end

  defp message_name(message) when is_atom(message), do: message
  defp message_name(_message), do: @redacted
end
