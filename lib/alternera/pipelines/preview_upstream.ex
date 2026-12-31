defmodule Alternera.Pipelines.PreviewUpstream do
  @moduledoc """
  The upstream call in the pipeline editor's preview (`Pipelines.Preview`):
  the request as the request side's steps leave it, sent on, and the
  response the response side then runs on.

  The preview shows it as a node in the Implementation, between Before and
  After, in one of four states:

    * `"answered"`: a step answered (a Respond, or On error), so live
      traffic would not contact the upstream;
    * `"no_upstream"`: the exchange came through an answer-only reverse
      site (no upstream) and no step answered it or moved it to another
      host or port, so live traffic gets the proxy's own 404 and After
      does not run;
    * `"recorded"`: the response side runs on the exchange's recorded
      response. It is `stale?` when the request the preview forwards
      differs from the one the exchange forwarded (`recorded/1`): the
      pipeline as edited sends something else, and the recorded answer may
      not be what the upstream would give it;
    * `"called"`: the response side runs on the response of a call made
      from the preview ("Call upstream now"), kept in
      `pipelines.step_outputs` under `key/0` (`Pipelines.SavedStepOutputs`, the
      same entry as a played step's), `stale?` when its fingerprint
      differs from the forwarded request's.

  Playing sends the forwarded request straight to the upstream through
  `Proxy.ReplayExecutor`'s `:direct` mode (the sender is the
  `config :alternera, :upstream_play` seam, read through
  `Alternera.ScopedEnv` so a test can stub it for its own process tree):
  the SSRF guard and the tenant's TLS verification apply, no pipeline
  runs and nothing is recorded, so the saved copy is the only trace. Only an exchange of the
  forward door plays: a reverse site's upstream is its own configuration,
  not the request URL, and direct mode applies no upstream client
  certificate. The wait is the timeout a Configuration step set
  (`timeout_ms`), else `default_timeout_ms/0`.

  The fingerprint covers the method, the URL, the headers (names
  lowercased, sorted; the framing and hop-by-hop ones the proxy owns left
  out, `ignored_headers/0`) and the body.

  The kept copy holds the response body whole up to
  `Defaults.in_memory_hold_max_bytes/0`, the most the preview holds of a
  body, so a later preview runs the response side on the body the call
  answered and not on a cut of it. Up to 64 KB (`SavedStepOutputs.max_value_bytes/0`)
  it stays in the entry; above, `keep_body/3` writes it, redacted as the
  entry is, to `body_file/2` in the tenant's part of the body storage
  directory (one file per pipeline, replaced by the next call) and the
  entry names it (`"file" => true`). A body over the bound is cut to 64 KB
  as the request's is, and the preview reports it as cut.

  A response with a `Content-Encoding` is decoded before the response side
  runs on it and before it is kept (`decoded_body/2`), as the codecs decode
  a held body for the body steps (`Streaming.BodyRewrite`): the same
  codings, a single one, within the same 16 MiB. The headers are kept as
  the upstream sent them, `Content-Encoding` included, and the kept body
  names the coding it was decoded from (`"decoded_from"`). A body that
  cannot be decoded (an unknown coding, several, a broken or truncated
  stream, one that inflates past the bound) is not kept: the entry says
  why (`"undecoded"`), and the response side runs without a body, as on
  traffic. An entry kept before bodies were decoded has a coded
  `Content-Encoding` and no `"decoded_from"`; `saved_response/2` decodes
  its body when it is read.
  """

  require Logger

  alias Alternera.BodyStorage
  alias Alternera.Compression
  alias Alternera.LogSafe
  alias Alternera.Pipelines.ExchangeSnapshot
  alias Alternera.Pipelines.SavedStepOutputs
  alias Alternera.Pipelines.WireSecrets
  alias Alternera.Proxy.DraftCall
  alias Alternera.Proxy.ForwardCall
  alias Alternera.Proxy.ReplayExecutor
  alias Alternera.Settings.Defaults

  @key "__upstream__"

  @default_timeout_ms 10_000

  # The codings the codecs decode a held body from (`Streaming.BodyRewrite`).
  @decodable_codings ~w(gzip x-gzip deflate br zstd)

  @safe_methods ~w(GET HEAD OPTIONS)

  # Owned by the proxy or the transport on the way out, so never part of
  # what the pipeline decides to send. `ignored_headers/0` adds the depth
  # header (`ForwardCall.depth_header/0`).
  @ignored_headers ~w(host content-length connection keep-alive proxy-connection
    proxy-authorization proxy-authenticate te trailer transfer-encoding upgrade)

  # Above this a kept response body goes to a file (`keep_body/3`): the cap
  # of one saved value. Read at run time: `SavedStepOutputs` aliases this module.
  defp inline_body_max, do: SavedStepOutputs.max_value_bytes()

  defp inline_body_kb, do: div(inline_body_max(), 1024)

  @doc "The `step_outputs` key the played upstream response is kept under."
  @spec key() :: String.t()
  def key, do: @key

  @doc "The wait for a played upstream when no Configuration step set one."
  @spec default_timeout_ms() :: pos_integer()
  def default_timeout_ms, do: @default_timeout_ms

  @doc "The header names the fingerprint leaves out."
  @spec ignored_headers() :: [String.t()]
  def ignored_headers,
    do: [ForwardCall.depth_header(), DraftCall.header() | @ignored_headers]

  @doc "Whether playing `method` only reads (it plays without a confirmation)."
  @spec safe_method?(String.t()) :: boolean()
  def safe_method?(method), do: String.upcase(to_string(method)) in @safe_methods

  @doc """
  The forwarded request: `%{method, url, headers, body}`, headers a list of
  `{name, value}` as the steps left them.
  """
  @spec forwarded(String.t(), String.t(), map() | list() | nil, binary() | nil) :: map()
  def forwarded(method, url, headers, body) do
    %{
      method: method |> to_string() |> String.upcase(),
      url: canonical_url(url),
      headers: header_list(headers),
      body: body || <<>>
    }
  end

  @doc """
  `forwarded` as the steps stamped it, for a run whose token is `token`
  (`Pipelines.WireSecrets`): the request with its secret references as
  the settings write them, which the preview shows, fingerprints and
  compares, carrying the stamped one under `:wire` for `play/4` to send.
  """
  @spec with_wire(map(), WireSecrets.token()) :: map()
  def with_wire(forwarded, token) do
    forwarded
    |> WireSecrets.unstamp_term()
    |> Map.put(:wire, Map.put(forwarded, :secret_token, token))
  end

  @doc "The fingerprint of a forwarded request (see the module doc)."
  @spec fingerprint(map()) :: String.t()
  def fingerprint(forwarded) do
    SavedStepOutputs.fingerprint([
      forwarded.method,
      forwarded.url,
      comparable_headers(forwarded.headers),
      forwarded.body
    ])
  end

  @doc """
  What changed between two forwarded requests, as `SavedStepOutputs.shown/2`
  says it for a step: `"method"`, `"URL"`, `"headers"`, `"body"`; `[]` when
  nothing did. A body that is unknown on either side (nil) is not compared.
  """
  @spec changed(map(), map()) :: [String.t()]
  def changed(then, now) do
    for {true, part} <- [
          {then.method != now.method, "method"},
          {then.url != now.url, "URL"},
          {comparable_headers(then.headers) != comparable_headers(now.headers), "headers"},
          {is_binary(then.body) and is_binary(now.body) and then.body != now.body, "body"}
        ],
        do: part
  end

  @doc """
  `forwarded` as a kept copy of it would read: header values, the URL's
  query and a text body redacted for `tenant_id` (`SavedStepOutputs.redact_record/2`),
  so it can be compared with the request a kept response was called with.
  """
  @spec redacted(map(), String.t() | nil) :: map()
  def redacted(forwarded, tenant_id) do
    body =
      if String.valid?(forwarded.body),
        do: %{"text" => forwarded.body},
        else: %{"base64" => Base.encode64(forwarded.body)}

    %{"request" => request} =
      SavedStepOutputs.redact_record(
        %{
          "request" => %{
            "url" => forwarded.url,
            "headers" => Enum.map(forwarded.headers, fn {n, v} -> [n, v] end),
            "body" => body
          }
        },
        tenant_id
      )

    %{
      forwarded
      | url: request["url"],
        headers: Enum.map(request["headers"], fn [n, v] -> {n, v} end),
        body: redacted_body(request["body"])
    }
  end

  defp redacted_body(%{"text" => text}), do: text

  defp redacted_body(%{"base64" => data}) do
    case Base.decode64(data) do
      {:ok, bytes} -> bytes
      :error -> nil
    end
  end

  defp redacted_body(_body), do: nil

  @doc """
  The request the exchange forwarded, as recorded: its method and headers
  (as forwarded), the URL it was sent to (`forwarded_url`, else its URL),
  the Host it was sent with, and the body as forwarded when the recording
  tells it apart (`body`: the request body after its steps, or nil when
  unknown). `request_body` is the recorded body as the client sent it,
  which is the forwarded one when no request body step rewrote it.
  """
  @spec recorded(map(), {:ok, binary()} | {:error, term()}) :: map()
  def recorded(exchange, request_body) do
    headers =
      exchange
      |> Map.get(:request_headers)
      |> header_list()
      |> put_host(Map.get(exchange, :forwarded_host))

    %{
      method: exchange |> Map.get(:method) |> to_string() |> String.upcase(),
      url: canonical_url(Map.get(exchange, :forwarded_url) || Map.get(exchange, :url)),
      headers: headers,
      body: recorded_body(exchange, request_body)
    }
  end

  # A rewritten request body is recorded under `rewritten_bodies`; only a
  # whole inline one can be compared.
  defp recorded_body(exchange, request_body) do
    case Map.get(exchange, :rewritten_bodies) do
      %{"request" => %{"truncated" => true}} ->
        nil

      %{"request" => %{"storage_type" => "inline_text", "text" => text}} when is_binary(text) ->
        text

      %{"request" => _other} ->
        nil

      _none ->
        case request_body do
          {:ok, body} -> body
          _none -> nil
        end
    end
  end

  @doc """
  `url` without its scheme's default port: the recording writes
  `https://h:443/p` where the preview builds `https://h/p`, and the two name
  the same request.
  """
  @spec canonical_url(String.t() | nil) :: String.t() | nil
  def canonical_url(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host} = uri when is_binary(scheme) and is_binary(host) ->
        # `URI.to_string/1` leaves out the scheme's default port.
        URI.to_string(uri)

      _other ->
        url
    end
  end

  def canonical_url(url), do: url

  defp put_host(headers, nil), do: headers

  defp put_host(headers, host) do
    Enum.reject(headers, fn {name, _} -> String.downcase(name) == "host" end) ++ [{"host", host}]
  end

  @doc """
  Whether the exchange may be played: `:ok`, or `{:error, reason}` for an
  exchange of the reverse door.
  """
  @spec playable(map()) :: :ok | {:error, String.t()}
  def playable(exchange) do
    if to_string(Map.get(exchange, :direction) || "forward") == "reverse",
      do:
        {:error,
         "a reverse-proxy exchange's upstream comes from its site, which a call from the preview cannot follow"},
      else: :ok
  end

  @doc """
  Sends `forwarded` to the upstream once (the sender seam, see the module
  doc) and answers the played entry for `SavedStepOutputs.entry/2` and the
  response, `%{status, headers, body}` with `body` as `decoded_body/2`
  answers it; or `{:error, message}` (logged) when the call failed.
  """
  @spec play(map(), map(), String.t() | nil, map()) :: {:ok, map(), map()} | {:error, String.t()}
  def play(forwarded, exchange, tenant_id, directives) do
    timeout = timeout_ms(directives)

    # The request leaves the proxy here: the secret references the steps
    # stamped into it (`with_wire/2`) are resolved now, and nowhere earlier
    # (`Pipelines.WireSecrets`). `forwarded` itself, and so the result and
    # the kept copy, keep the references as the settings write them.
    wire = Map.get(forwarded, :wire, forwarded)
    token = Map.get(wire, :secret_token)

    with {:ok, url} <- WireSecrets.resolve_url(wire.url, tenant_id, token),
         {:ok, headers} <- WireSecrets.resolve_headers(wire.headers, tenant_id, token),
         {:ok, body} <- WireSecrets.resolve_body(wire.body, tenant_id, token) do
      attrs = %{
        method: forwarded.method,
        url: url,
        headers: headers,
        body: body,
        client_protocol: Map.get(exchange, :client_protocol),
        mode: :direct,
        tenant_id: tenant_id
      }

      play_resolved(forwarded, attrs, timeout)
    else
      {:error, message} ->
        Logger.warning(
          "Pipeline preview: playing the upstream #{forwarded.method} " <>
            "#{LogSafe.url(forwarded.url)} failed: #{message}"
        )

        {:error, message}
    end
  end

  defp play_resolved(forwarded, attrs, timeout) do
    case sender().replay(attrs, timeout: timeout) do
      {:ok, %{status: status} = response} ->
        headers = header_list(Map.get(response, :headers))

        response = %{
          status: status,
          headers: headers,
          body: decoded_body(headers, Map.get(response, :body) || <<>>)
        }

        played = %{
          plugin: "upstream",
          fingerprint: fingerprint(forwarded),
          writes: [],
          summary: %{status: status},
          record: record(forwarded, response)
        }

        {:ok, played, response}

      {:error, message} ->
        Logger.warning(
          "Pipeline preview: playing the upstream #{forwarded.method} " <>
            "#{LogSafe.url(forwarded.url)} failed: #{inspect(message)}"
        )

        {:error, to_string(message)}
    end
  end

  defp sender, do: Alternera.ScopedEnv.get(:upstream_play, ReplayExecutor)

  defp timeout_ms(directives) when is_map(directives) do
    case Map.get(directives, :timeout_ms) || Map.get(directives, "timeout_ms") do
      ms when is_integer(ms) and ms > 0 ->
        ms

      ms when is_binary(ms) ->
        case Integer.parse(ms) do
          {n, ""} when n > 0 -> n
          _other -> @default_timeout_ms
        end

      _none ->
        @default_timeout_ms
    end
  end

  defp timeout_ms(_directives), do: @default_timeout_ms

  @doc """
  The response a saved upstream entry holds, for the response side:
  `%{status, headers, body}`, `body` being `{:ok, binary}` or
  `{:error, reason}` when the copy cut it or its file cannot be read. A
  body kept in a file (`keep_body/3`) is read from `file`, the pipeline's
  `body_file/2`; without one it is not read.
  """
  @spec saved_response(SavedStepOutputs.entry(), Path.t() | nil) :: map() | nil
  def saved_response(entry, file \\ nil)

  def saved_response(%{"record" => %{"response" => %{"status" => status} = response}}, file) do
    headers = Enum.map(Map.get(response, "headers") || [], fn [n, v] -> {n, v} end)

    body =
      case Map.get(response, "body") do
        %{"truncated" => true, "size" => size} when is_integer(size) ->
          if size > Defaults.in_memory_hold_max_bytes(),
            do:
              {:error,
               "the called response's body (#{size} bytes) is over the " <>
                 "#{Defaults.in_memory_hold_max_bytes()} bytes a preview holds, " <>
                 "so only its first #{inline_body_kb()} KB were kept"},
            else:
              {:error,
               "the called response's body was cut at #{inline_body_kb()} KB when it was kept; " <>
                 "call the upstream again to keep it whole"}

        %{"truncated" => true} ->
          {:error,
           "the called response's body was cut at #{inline_body_kb()} KB when it was kept; " <>
             "call the upstream again to keep it whole"}

        %{"file" => true} = kept ->
          kept |> read_kept_body(file) |> kept_bytes(kept, headers)

        %{"undecoded" => reason} when is_binary(reason) ->
          {:error, reason}

        %{"text" => text} = kept ->
          kept_bytes({:ok, text}, kept, headers)

        %{"base64" => data} = kept ->
          kept_bytes(decode_saved_body(data), kept, headers)

        _none ->
          {:ok, <<>>}
      end

    %{status: status, headers: headers, body: body}
  end

  def saved_response(_entry, _file), do: nil

  # An entry kept before called responses were decoded (aa29c7002, the
  # 2026-10-12 change) holds the body as the upstream coded it, with no
  # `"decoded_from"`: it is decoded here, as a call made now would be, so
  # the response side never runs on coded bytes.
  defp kept_bytes({:ok, bytes}, kept, headers) when not is_map_key(kept, "decoded_from"),
    do: decoded_body(headers, bytes)

  defp kept_bytes(body, _kept, _headers), do: body

  @doc """
  Where pipeline `pipeline_id` keeps its called response's body when it is
  over 64 KB: `{root}/{tenant_id}/pipelines/{pipeline_id}/upstream_response.bin`,
  beside the tenant's mock bodies (configuration, which the recorded-traffic
  sweeps leave alone). Nil unless both ids are UUIDs, since they become
  path segments.
  """
  @spec body_file(String.t() | nil, String.t() | nil) :: Path.t() | nil
  def body_file(tenant_id, pipeline_id) do
    with {:ok, tenant} <- Ecto.UUID.cast(tenant_id || ""),
         {:ok, pipeline} <- Ecto.UUID.cast(pipeline_id || "") do
      Path.join([
        BodyStorage.storage_root(),
        tenant,
        "pipelines",
        pipeline,
        "upstream_response.bin"
      ])
    else
      :error -> nil
    end
  end

  @doc """
  `entry` (a saved upstream entry, redacted) with its response body moved
  to `body_file/2` when it is over 64 KB, and the previous call's file
  removed when it is not. A body that cannot be written is cut to 64 KB
  as one over the bound is (logged), so the entry never grows past what
  the pipeline row is meant to hold.
  """
  @spec keep_body(SavedStepOutputs.entry(), String.t() | nil, String.t() | nil) ::
          SavedStepOutputs.entry()
  def keep_body(%{"record" => %{"response" => %{"body" => body}}} = entry, tenant_id, pipeline_id)
      when is_map(body) do
    path = body_file(tenant_id, pipeline_id)

    kept =
      case kept_bytes(body) do
        {format, bytes} ->
          if byte_size(bytes) > inline_body_max() do
            write_kept_body(path, format, bytes, body)
          else
            remove_kept_body(path)
            body
          end

        nil ->
          remove_kept_body(path)
          body
      end

    put_in(
      entry,
      ["record", "response", "body"],
      Map.merge(kept, Map.take(body, ["decoded_from"]))
    )
  end

  def keep_body(entry, _tenant_id, _pipeline_id), do: entry

  @doc "Removes pipeline `pipeline_id`'s kept response body file, if any."
  @spec forget_body(String.t() | nil, String.t() | nil) :: :ok
  def forget_body(tenant_id, pipeline_id) do
    remove_kept_body(body_file(tenant_id, pipeline_id))
    :ok
  end

  defp kept_bytes(%{"text" => text, "truncated" => false}) when is_binary(text),
    do: {"text", text}

  defp kept_bytes(%{"base64" => data, "truncated" => false}) when is_binary(data) do
    case Base.decode64(data) do
      {:ok, bytes} -> {"binary", bytes}
      :error -> nil
    end
  end

  defp kept_bytes(_body), do: nil

  defp write_kept_body(nil, format, bytes, _body) do
    Logger.error(
      "Pipeline preview: the called response's body could not be kept in a file: " <>
        "the tenant or pipeline id is not a UUID"
    )

    cut_kept(format, bytes)
  end

  defp write_kept_body(path, format, bytes, _body) do
    # Written beside and renamed over, so a preview reading the previous
    # call's file never reads half of this one.
    tmp = path <> ".tmp-" <> Integer.to_string(System.unique_integer([:positive]))

    # Only the proxy's own user reads it, as `Proxy.BodySpool` keeps a held
    # body: a response can carry what the tenant's patterns do not redact.
    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(tmp, bytes),
         :ok <- File.chmod(tmp, 0o600),
         :ok <- File.rename(tmp, path) do
      %{"file" => true, "format" => format, "size" => byte_size(bytes), "truncated" => false}
    else
      {:error, reason} ->
        Logger.error(
          "Pipeline preview: failed to write the called response's body to #{path}: " <>
            inspect(reason)
        )

        _ = File.rm(tmp)
        cut_kept(format, bytes)
    end
  end

  defp cut_kept("text", bytes),
    do: %{
      "text" => ExchangeSnapshot.cut_body(bytes),
      "size" => byte_size(bytes),
      "truncated" => true
    }

  defp cut_kept(_binary, bytes) do
    %{
      "base64" => Base.encode64(binary_part(bytes, 0, inline_body_max())),
      "size" => byte_size(bytes),
      "truncated" => true
    }
  end

  defp remove_kept_body(nil), do: :ok

  defp remove_kept_body(path) do
    case File.rm(path) do
      :ok ->
        :ok

      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        Logger.error(
          "Pipeline preview: failed to remove the kept body #{path}: #{inspect(reason)}"
        )

        :ok
    end
  end

  # The file is the pipeline's (`body_file/2`, built from its ids), never a
  # path the entry names, so a hand-edited entry cannot point a preview at
  # another file. One whose size differs from the entry's is another call's.
  defp read_kept_body(_kept, nil),
    do: {:error, "the called response's body is kept in a file this preview cannot read"}

  defp read_kept_body(%{"size" => size}, file) do
    case File.read(file) do
      {:ok, bytes} when byte_size(bytes) == size ->
        {:ok, bytes}

      {:ok, bytes} ->
        Logger.warning(
          "Pipeline preview: the kept body #{file} holds #{byte_size(bytes)} bytes, " <>
            "the entry #{inspect(size)}"
        )

        {:error,
         "the called response's kept body no longer matches the call; call the upstream again"}

      {:error, reason} ->
        Logger.warning(
          "Pipeline preview: failed to read the kept body #{file}: #{inspect(reason)}"
        )

        {:error, "the called response's kept body could not be read; call the upstream again"}
    end
  end

  # A kept binary body is base64; one that does not decode (a hand-edited or
  # damaged entry) is reported as not previewed, never raised.
  defp decode_saved_body(data) do
    case Base.decode64(data) do
      {:ok, body} ->
        {:ok, body}

      :error ->
        Logger.warning("Pipeline preview: the kept upstream response body is not valid base64")
        {:error, "the kept response's body could not be read"}
    end
  end

  # The copy of the call, in the shape of a Request step's record.
  defp record(forwarded, response) do
    %{
      "request" => %{
        "method" => forwarded.method,
        "url" => forwarded.url,
        "headers" => Enum.map(forwarded.headers, fn {n, v} -> [n, v] end),
        "body" => copy_body(forwarded.body)
      },
      "response" => %{
        "status" => response.status,
        "headers" => Enum.map(response.headers, fn {n, v} -> [n, v] end),
        "body" => kept_response_body(response),
        "exchange_id" => nil
      }
    }
  end

  @doc """
  The body of a called response as the response side takes it:
  `{:ok, body}` decoded from the `Content-Encoding` among `headers` (as
  is when there is none), or `{:error, reason}` (logged) for a coding the
  proxy does not decode on traffic either (an unknown one, or several), a
  stream that does not decode or is cut short, and one that inflates past
  `Defaults.in_memory_hold_max_bytes/0`. `what` names the body in the
  reason and the log ("the called response's", or "the answer's" for one
  a step answered with, such as a response cache's hit).
  """
  @spec decoded_body([{String.t(), String.t()}], binary(), String.t()) ::
          {:ok, binary()} | {:error, String.t()}
  def decoded_body(headers, body, what \\ "the called response's") do
    coding = decoded_from(headers)

    cond do
      coding == "identity" ->
        {:ok, body}

      coding not in @decodable_codings ->
        undecoded(
          what,
          coding,
          "it is in content-encoding #{inspect(coding)}, which is not decoded"
        )

      true ->
        case Compression.decompress_capped(body, coding, Defaults.in_memory_hold_max_bytes()) do
          {:ok, decoded} ->
            {:ok, decoded}

          {:error, :decompressed_too_large} ->
            undecoded(
              what,
              coding,
              "it inflates past the #{Defaults.in_memory_hold_max_bytes()} bytes a preview holds"
            )

          {:error, reason} ->
            undecoded(what, coding, "it does not decode as #{coding} (#{inspect(reason)})")
        end
    end
  end

  defp undecoded(what, coding, why) do
    Logger.warning("Pipeline preview: #{what} #{coding} body is not decoded: #{why}")
    {:error, "#{what} body cannot be previewed: #{why}"}
  end

  # The response's body as kept: decoded and whole up to the preview's
  # bound, naming the coding it was decoded from; or why it was not.
  defp kept_response_body(%{headers: headers, body: {:ok, body}}) do
    kept = copy_body(body, Defaults.in_memory_hold_max_bytes())

    case decoded_from(headers) do
      "identity" -> kept
      coding -> Map.put(kept, "decoded_from", coding)
    end
  end

  defp kept_response_body(%{body: {:error, reason}}),
    do: %{"undecoded" => reason, "truncated" => false}

  # The response's coding, normalized; `"identity"` when it has none.
  defp decoded_from(headers) do
    headers
    |> Enum.find_value(fn {name, value} ->
      if String.downcase(name) == "content-encoding", do: value
    end)
    |> Compression.normalize_encoding()
  end

  # The request's body is kept up to 64 KB, the response's whole up to the
  # preview's bound (`keep_body/3` moves a large one to a file).
  defp copy_body(body, keep_max \\ ExchangeSnapshot.max_body_size()) do
    max = ExchangeSnapshot.max_body_size()
    cut? = byte_size(body) > keep_max

    cond do
      not cut? and String.valid?(body) ->
        %{"text" => body, "size" => byte_size(body), "truncated" => false}

      not cut? ->
        %{"base64" => Base.encode64(body), "size" => byte_size(body), "truncated" => false}

      String.valid?(body) ->
        %{
          "text" => ExchangeSnapshot.cut_body(body),
          "size" => byte_size(body),
          "truncated" => true
        }

      true ->
        %{
          "base64" => Base.encode64(binary_part(body, 0, max)),
          "size" => byte_size(body),
          "truncated" => true
        }
    end
  end

  # Headers compared: names lowercased, the ignored ones out, sorted.
  defp comparable_headers(headers) do
    ignored = ignored_headers()

    headers
    |> Enum.map(fn {name, value} -> {String.downcase(name), value} end)
    |> Enum.reject(fn {name, _} -> name in ignored end)
    |> Enum.sort()
  end

  defp header_list(headers) when is_map(headers) or is_list(headers) do
    Enum.flat_map(headers, fn
      {name, values} when is_list(values) -> Enum.map(values, &{to_string(name), to_string(&1)})
      {name, value} -> [{to_string(name), to_string(value)}]
      [name, value] -> [{to_string(name), to_string(value)}]
    end)
  end

  defp header_list(_headers), do: []
end
