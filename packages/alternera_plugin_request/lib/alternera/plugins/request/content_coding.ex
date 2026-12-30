defmodule Alternera.Plugins.Request.ContentCoding do
  @moduledoc """
  Decodes a Request step's response body before anything reads it (spec
  056 decision 10). The step sends no `Accept-Encoding`, but a backend may
  code its body anyway, and no step or client could read the bytes then.

    * `gzip` (and `x-gzip`) and `deflate` are decoded; `Content-Encoding`
      is dropped from the response, and `Content-Length` with it, since it
      counted the coded bytes. `deflate` is the zlib format RFC 9110 names;
      the raw deflate some servers send is taken too.
    * `identity`, or no `Content-Encoding`, leaves the body as it is.
    * Any other coding (`br`, `zstd`, several codings) is refused:
      `{:error, "unsupported_encoding", message}`.

  In a phase that spools bodies the decoded bytes go to a spool of the
  step's own (`Plugin.Host.open_body_spool/2`), which keeps little in
  memory and claims its disk as it grows. Elsewhere a body in memory is
  decoded in memory, to at most `Host.in_memory_hold_max_bytes/0`; one the
  call spooled to a file (`Plugin.Body`) is decoded a chunk at a time into
  a new file beside it, and the coded file is removed. The decoded size is
  held to `cap` bytes (the call's cap), so a small coded body cannot unpack
  into an unbounded one; past it the step fails `unsupported_encoding` too,
  since the proxy cannot hold what the body decodes to.
  """

  require Logger

  alias Alternera.Plugin.Body
  alias Alternera.Plugin.Host

  @chunk_bytes 65_536

  @type response :: %{required(:headers) => [{String.t(), String.t()}], required(:body) => term()}

  @doc """
  The response with its body decoded and its coding headers dropped, or
  `{:error, "unsupported_encoding", message}`. `cap` is the most bytes the
  decoded body may hold, `spool` the step's `context.body_spool`.
  """
  @spec decode(response(), pos_integer(), term()) ::
          {:ok, response()} | {:error, String.t(), String.t()}
  def decode(%{headers: headers} = response, cap, spool \\ nil) do
    case coding(headers) do
      nil ->
        {:ok, response}

      "identity" ->
        {:ok, %{response | headers: drop_coding(headers)}}

      coding when coding in ["gzip", "x-gzip", "deflate"] ->
        with {:ok, body} <- decode_body(response.body, coding, cap, spool) do
          {:ok, %{response | body: body, headers: drop_coding(headers)}}
        end

      other ->
        {:error, "unsupported_encoding",
         "the response is coded #{inspect(other)}, which the Request step cannot decode (it decodes gzip and deflate)"}
    end
  end

  @doc """
  `headers` as `decode/2` leaves them once it decoded the body: for a body
  that is stored decoded beside the headers it came with. A coding the step
  does not decode stays, so such a body is still refused.
  """
  @spec decoded_headers([{String.t(), String.t()}]) :: [{String.t(), String.t()}]
  def decoded_headers(headers) do
    if coding(headers) in ["gzip", "x-gzip", "deflate"],
      do: drop_coding(headers),
      else: headers
  end

  defp coding(headers) do
    case for({name, value} <- headers, String.downcase(name) == "content-encoding", do: value) do
      [] ->
        nil

      values ->
        values
        |> Enum.flat_map(&String.split(&1, ","))
        |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
        |> Enum.reject(&(&1 in ["", "identity"]))
        |> case do
          [] -> "identity"
          [one] -> one
          several -> Enum.join(several, ", ")
        end
    end
  end

  defp drop_coding(headers),
    do:
      Enum.reject(headers, fn {name, _value} ->
        String.downcase(name) in ["content-encoding", "content-length"]
      end)

  # A body given as bare bytes comes back so while it is held in memory.
  defp decode_body(body, coding, cap, spool) when is_binary(body),
    do: decode_body({:inline, body}, coding, cap, spool) |> unwrap_inline()

  defp decode_body(body, coding, cap, spool) when spool != nil do
    result =
      body
      |> windows(coding)
      |> Enum.reduce_while(:corrupt, fn window, _acc ->
        case decode_to_spool(body, window, cap, spool) do
          :corrupt -> {:cont, :corrupt}
          other -> {:halt, other}
        end
      end)

    case result do
      {:ok, decoded} ->
        Body.release(body)
        {:ok, decoded}

      :corrupt ->
        {:error, "unsupported_encoding", corrupt(coding)}

      error ->
        error
    end
  end

  defp decode_body({:inline, bytes} = body, coding, cap, nil) do
    cap = min(cap, Host.in_memory_hold_max_bytes())

    body
    |> windows(coding)
    |> Enum.reduce_while({:error, "unsupported_encoding", corrupt(coding)}, fn window, acc ->
      case inflate([bytes], window, cap, {:binary, []}) do
        {:ok, decoded} -> {:halt, {:ok, {:inline, IO.iodata_to_binary(decoded)}}}
        {:error, :cap, _sink} -> {:halt, too_large(cap)}
        {:error, _data, _sink} -> {:cont, acc}
      end
    end)
  end

  defp decode_body({:file, path, _size} = body, coding, cap, nil) do
    # One attempt only: a spooled body is streamed once, so the in-memory
    # fallback to the other deflate framing is not tried. A raw-deflate
    # body whose first two bytes happen to read as a zlib header fails as
    # corrupt here.
    window = body |> windows(coding) |> hd()
    out = "#{path}.decoded-#{System.unique_integer([:positive])}"

    result =
      File.open(out, [:write, :binary, :raw], fn fd ->
        inflate(Body.stream(body, @chunk_bytes), window, cap, {:file, fd, 0})
      end)

    case result do
      {:ok, {:ok, size}} ->
        Body.release(body)
        {:ok, {:file, out, size}}

      {:ok, {:error, :cap, _sink}} ->
        File.rm(out)
        too_large(cap)

      {:ok, {:error, {:write, reason}, _sink}} ->
        File.rm(out)

        Logger.error(
          "Request step: could not write the decoded response to #{out}: #{inspect(reason)}"
        )

        {:error, "unsupported_encoding",
         "the decoded response could not be written (#{inspect(reason)})"}

      {:ok, {:error, _data, _sink}} ->
        File.rm(out)
        {:error, "unsupported_encoding", corrupt(coding)}

      {:error, reason} ->
        Logger.error(
          "Request step: could not open #{out} for the decoded response: #{inspect(reason)}"
        )

        {:error, "unsupported_encoding",
         "the decoded response could not be written (#{inspect(reason)})"}
    end
  end

  # One attempt into a spool of the step's own; whatever does not end as
  # the body gives the spool up, unless a failed write already has.
  defp decode_to_spool(body, window, cap, opts) do
    name = Integer.to_string(System.unique_integer([:positive]))

    with {:ok, spool} <- Host.open_body_spool(opts, name),
         {:ok, spool} <- inflate(Body.stream(body, @chunk_bytes), window, cap, {:spool, spool}),
         {:ok, decoded} <- Host.close_body_spool(spool) do
      {:ok, decoded}
    else
      {:error, {:spool, message}, _spent} ->
        not_held(message)

      {:error, reason, {:spool, spool}} ->
        Host.discard_body_spool(spool)
        if reason == :cap, do: too_large(cap), else: :corrupt

      {:error, _cause, message} ->
        not_held(message)

      {:error, message} ->
        not_held(message)
    end
  end

  # The application's load, not the body's coding: as a call it could not
  # hold the answer of.
  defp not_held(message),
    do: {:error, "unavailable", "the decoded response could not be held: #{message}"}

  defp unwrap_inline({:ok, {:inline, bytes}}), do: {:ok, bytes}
  defp unwrap_inline(error), do: error

  # The zlib window bits to try: gzip's; for deflate the zlib format, or
  # raw deflate when the first two bytes are no zlib header.
  defp windows(body, coding), do: attempts(coding, Body.read_prefix(body, 2))

  defp attempts(coding, _head) when coding in ["gzip", "x-gzip"], do: [31]

  defp attempts("deflate", <<cmf, flg, _rest::binary>>)
       when Bitwise.band(cmf, 0x0F) == 8 and rem(cmf * 256 + flg, 31) == 0,
       do: [15, -15]

  defp attempts("deflate", _head), do: [-15, 15]

  # `{:error, reason, sink}` hands the sink back as it then was, for the
  # caller to give up.
  defp inflate(chunks, window, cap, sink) do
    z = :zlib.open()

    try do
      :ok = :zlib.inflateInit(z, window)

      chunks
      |> Enum.reduce_while({:ok, sink, 0}, fn chunk, {:ok, sink, size} ->
        case feed(z, chunk, sink, size, cap) do
          {:ok, sink, size} -> {:cont, {:ok, sink, size}}
          {:error, _reason, _sink} = error -> {:halt, error}
        end
      end)
      |> ended(z)
      |> case do
        {:ok, {:binary, parts}, _size} -> {:ok, Enum.reverse(parts)}
        {:ok, {:file, _fd, size}, _total} -> {:ok, size}
        {:ok, {:spool, spool}, _size} -> {:ok, spool}
        error -> error
      end
    after
      :zlib.close(z)
    end
  end

  # The whole body was fed: the stream must have reached its end too.
  # `safeInflate/2` answers `:finished` once it used up the input it was
  # given, which a body cut short does as well; `inflateEnd/1` raises
  # `data_error` (answered as `:data`) when the stream is not
  # complete, so a shortened body fails instead of passing shorter.
  defp ended({:ok, sink, _size} = result, z) do
    :ok = :zlib.inflateEnd(z)
    result
  rescue
    ErlangError -> {:error, :data, sink}
  end

  defp ended(error, _z), do: error

  defp feed(z, chunk, sink, size, cap) do
    case safe_inflate(z, chunk) do
      {:continue, output} ->
        with {:ok, sink, size} <- put(sink, output, size, cap), do: feed(z, [], sink, size, cap)

      {:finished, output} ->
        put(sink, output, size, cap)

      {:need_dictionary, _adler, _output} ->
        {:error, :data, sink}

      :data_error ->
        {:error, :data, sink}
    end
  end

  defp safe_inflate(z, chunk) do
    :zlib.safeInflate(z, chunk)
  rescue
    ErlangError -> :data_error
  end

  defp put(sink, output, size, cap) do
    bytes = IO.iodata_length(output)
    size = size + bytes

    cond do
      size > cap ->
        {:error, :cap, sink}

      bytes == 0 ->
        {:ok, sink, size}

      true ->
        case write(sink, output, bytes) do
          {:ok, sink} -> {:ok, sink, size}
          {:error, reason} -> {:error, reason, sink}
        end
    end
  end

  defp write({:binary, parts}, output, _bytes),
    do: {:ok, {:binary, [IO.iodata_to_binary(output) | parts]}}

  defp write({:file, fd, written}, output, bytes) do
    with :ok <- wrote(:file.write(fd, output)), do: {:ok, {:file, fd, written + bytes}}
  end

  defp write({:spool, spool}, output, _bytes) do
    case Host.write_body_spool(spool, output) do
      {:ok, spool} -> {:ok, {:spool, spool}}
      {:error, _cause, message} -> {:error, {:spool, message}}
    end
  end

  defp wrote(:ok), do: :ok
  defp wrote({:error, reason}), do: {:error, {:write, reason}}

  defp corrupt(coding),
    do: "the response says it is coded #{coding}, and its body does not decode as #{coding}"

  defp too_large(cap),
    do:
      {:error, "unsupported_encoding",
       "the response body decodes to more than #{cap} bytes, more than the step can hold"}
end
