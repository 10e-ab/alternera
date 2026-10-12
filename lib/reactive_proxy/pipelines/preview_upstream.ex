defmodule ReactiveProxy.Pipelines.PreviewUpstream do
  @moduledoc """
  The upstream call in the pipeline editor's preview (`Pipelines.Preview`):
  the request as the request side's steps leave it, sent on, and the
  response the response side then runs on.

  The preview shows it as a node between On receive and On send, in one of
  three states:

    * `"answered"`: a step answered (a Respond, or On error), so live
      traffic would not contact the upstream;
    * `"recorded"`: the response side runs on the exchange's recorded
      response. It is `stale?` when the request the preview forwards
      differs from the one the exchange forwarded (`recorded/1`): the
      pipeline as edited sends something else, and the recorded answer may
      not be what the upstream would give it;
    * `"called"`: the response side runs on the response of a call made
      from the preview ("Call upstream now"), kept in
      `pipelines.step_outputs` under `key/0` (`Pipelines.StepOutputs`, the
      same entry as a played step's), `stale?` when its fingerprint
      differs from the forwarded request's.

  Playing sends the forwarded request straight to the upstream through
  `Proxy.ReplayExecutor`'s `:direct` mode (the sender is the
  `config :reactive_proxy, :upstream_play` seam): the SSRF guard and the
  tenant's TLS verification apply, no pipeline runs and nothing is
  recorded, so the saved copy is the only trace. Only an exchange of the
  forward door plays: a reverse site's upstream is its own configuration,
  not the request URL, and direct mode applies no upstream client
  certificate. The wait is the timeout a Configuration step set
  (`timeout_ms`), else `default_timeout_ms/0`.

  The fingerprint covers the method, the URL, the headers (names
  lowercased, sorted; the framing and hop-by-hop ones the proxy owns left
  out, `ignored_headers/0`) and the body.
  """

  require Logger

  alias ReactiveProxy.Pipelines.StepOutputs
  alias ReactiveProxy.Pipelines.WireSecrets
  alias ReactiveProxy.Proxy.ReplayExecutor
  alias ReactiveProxy.Testing.ExchangeSnapshot

  @key "__upstream__"

  @default_timeout_ms 10_000

  @safe_methods ~w(GET HEAD OPTIONS)

  # Owned by the proxy or the transport on the way out, so never part of
  # what the pipeline decides to send.
  @ignored_headers ~w(host content-length connection keep-alive proxy-connection
    proxy-authorization proxy-authenticate te trailer transfer-encoding upgrade
    x-reactive-proxy-depth)

  @doc "The `step_outputs` key the played upstream response is kept under."
  @spec key() :: String.t()
  def key, do: @key

  @doc "The wait for a played upstream when no Configuration step set one."
  @spec default_timeout_ms() :: pos_integer()
  def default_timeout_ms, do: @default_timeout_ms

  @doc "The header names the fingerprint leaves out."
  @spec ignored_headers() :: [String.t()]
  def ignored_headers, do: @ignored_headers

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
    StepOutputs.fingerprint([
      forwarded.method,
      forwarded.url,
      comparable_headers(forwarded.headers),
      forwarded.body
    ])
  end

  @doc """
  What changed between two forwarded requests, as `StepOutputs.shown/2`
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
  query and a text body redacted for `tenant_id` (`StepOutputs.redact_record/2`),
  so it can be compared with the request a kept response was called with.
  """
  @spec redacted(map(), String.t() | nil) :: map()
  def redacted(forwarded, tenant_id) do
    body =
      if String.valid?(forwarded.body),
        do: %{"text" => forwarded.body},
        else: %{"base64" => Base.encode64(forwarded.body)}

    %{"request" => request} =
      StepOutputs.redact_record(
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
  doc) and answers the played entry for `StepOutputs.entry/2`, or
  `{:error, message}` (logged).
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
          "Pipeline preview: playing the upstream #{forwarded.method} #{forwarded.url} " <>
            "failed: #{message}"
        )

        {:error, message}
    end
  end

  defp play_resolved(forwarded, attrs, timeout) do
    case sender().replay(attrs, timeout: timeout) do
      {:ok, %{status: status} = response} ->
        response = %{
          status: status,
          headers: header_list(Map.get(response, :headers)),
          body: Map.get(response, :body) || <<>>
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
          "Pipeline preview: playing the upstream #{forwarded.method} #{forwarded.url} " <>
            "failed: #{inspect(message)}"
        )

        {:error, to_string(message)}
    end
  end

  defp sender, do: Application.get_env(:reactive_proxy, :upstream_play, ReplayExecutor)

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
  `{:error, reason}` when the copy cut it.
  """
  @spec saved_response(StepOutputs.entry()) :: map() | nil
  def saved_response(%{"record" => %{"response" => %{"status" => status} = response}}) do
    headers = Enum.map(Map.get(response, "headers") || [], fn [n, v] -> {n, v} end)

    body =
      case Map.get(response, "body") do
        %{"truncated" => true} ->
          {:error, "the called response's body was cut at 64 KB when it was kept"}

        %{"text" => text} ->
          {:ok, text}

        %{"base64" => data} ->
          decode_saved_body(data)

        _none ->
          {:ok, <<>>}
      end

    %{status: status, headers: headers, body: body}
  end

  def saved_response(_entry), do: nil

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
        "body" => copy_body(response.body),
        "exchange_id" => nil
      }
    }
  end

  defp copy_body(body) do
    max = ExchangeSnapshot.max_body_size()
    cut? = byte_size(body) > max

    if String.valid?(body) do
      %{"text" => ExchangeSnapshot.cut_body(body), "size" => byte_size(body), "truncated" => cut?}
    else
      %{
        "base64" => Base.encode64(binary_part(body, 0, min(byte_size(body), max))),
        "size" => byte_size(body),
        "truncated" => cut?
      }
    end
  end

  # Headers compared: names lowercased, the ignored ones out, sorted.
  defp comparable_headers(headers) do
    headers
    |> Enum.map(fn {name, value} -> {String.downcase(name), value} end)
    |> Enum.reject(fn {name, _} -> name in @ignored_headers end)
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
