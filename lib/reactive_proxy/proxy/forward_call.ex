defmodule ReactiveProxy.Proxy.ForwardCall do
  @moduledoc """
  A pipeline's Request step calls the forward side as a proxy user,
  in process (FR-045, FR-045a).

  The call is served by the forward door's own handler,
  `Streaming.H1PoolForwarder.handle_connection/2`, on a private loopback
  socket pair: this module listens on `127.0.0.1:0`, the handler accepts the
  one connection, and the request is written to the other end as a client
  of the forward port would write it. Everything the forward side does to a
  client's request therefore happens to the call too, in the same code:
  forward-side pipelines matched on the host and the proxy user (they add
  the called service's credentials, FR-047), mocks and spies, request and
  response body steps, the tenant's outbound protocols and the SSRF guard
  at the dial (FR-043), the H1 pool, and the recording.

  The forward port is not involved: no listener, no Authenticator, no
  tenant connection slot, no `SelfLoopGuard` exemption. The handler is
  started pre-authenticated, as the CONNECT tunnel starts it, with an
  `auth_info` built from the granted proxy user (`method: "pipeline"`).

  What the handler is told through its `:forward_call` option:

    * `exchange_id` — the id the call's exchange is recorded under, minted
      here so the step can link to it (FR-050);
    * `parent_exchange_id` — the exchange whose pipeline made the call,
      written to the call's row;
    * `secret_token` — the parent exchange's token, which the secret
      references the step wrote into the call are stamped with: the call's
      exchange takes it as its own, so they resolve at its upstream write
      (`Pipelines.WireSecrets`);
    * `report` — where the handler sends the error type when it fails the
      request with nothing to answer, so a timeout or a refused dial reaches
      the step as such and not as a 502 (FR-055). The forward retry policy is
      off for a call: the step retries (one level).

  The call is sent with `connection: close`, so the handler serves one
  request and closes, and the response is read to the close.
  """

  require Logger

  alias ReactiveProxy.Accounts.ProxyUser
  alias ReactiveProxy.Pipelines.Runner
  alias ReactiveProxy.Proxy.Streaming.{H1ChunkedDecoder, H1Grammar, H1PoolForwarder}

  @typedoc "One call, as the Request step builds it."
  @type call :: %{
          required(:method) => String.t(),
          required(:url) => String.t(),
          required(:tenant_id) => String.t(),
          required(:proxy_user_id) => String.t(),
          required(:timeout_ms) => pos_integer(),
          optional(:headers) => [{String.t(), String.t()}],
          optional(:body) => binary(),
          optional(:parent_exchange_id) => String.t() | nil,
          optional(:secret_token) => String.t() | nil,
          optional(:depth) => non_neg_integer()
        }

  @type response :: %{
          status: 100..599,
          headers: [{String.t(), String.t()}],
          body: binary(),
          exchange_id: String.t()
        }

  @type error_type :: String.t()

  @doc "The call, or its error type and message (see the moduledoc)."
  @callback request(call(), keyword()) ::
              {:ok, response()} | {:error, error_type(), String.t()}

  @behaviour __MODULE__

  # The address the call's exchange is recorded from: the proxy itself.
  @client_ip "127.0.0.1"

  # The request header that carries a call's depth across a hop (FR-056).
  # Both doors read it into the exchange's starting call depth and strip it
  # before forwarding.
  @depth_header "x-reactive-proxy-depth"

  # A response read into a step is held whole; this bounds it.
  @max_response_bytes 16 * 1024 * 1024

  # How long the handler may take to close after the response is read, for
  # its failure report to arrive.
  @handler_exit_grace_ms 1_000

  # The least it is given, even when the call's deadline has passed.
  @handler_min_grace_ms 100

  @doc "The request header that carries a call's depth."
  @spec depth_header() :: String.t()
  def depth_header, do: @depth_header

  @doc """
  The call depth a request arrives with (FR-056), from its lowercased
  header list: 0 for a client, the caller's depth plus one for a Request
  step's call. A value that is not a small non-negative integer counts as
  0; a client that sends a large one only makes its own pipelines refuse
  it. Both doors read it and strip the header before forwarding.
  """
  @spec call_depth([{String.t(), String.t()}]) :: non_neg_integer()
  def call_depth(headers) do
    with {_name, value} <- List.keyfind(headers, @depth_header, 0),
         {depth, ""} when depth in 0..64 <- Integer.parse(String.trim(value)) do
      depth
    else
      _ -> 0
    end
  end

  @doc "The largest response body a call reads."
  @spec max_response_bytes() :: pos_integer()
  def max_response_bytes, do: @max_response_bytes

  @impl true
  def request(call, opts \\ []) do
    deadline = System.monotonic_time(:millisecond) + call.timeout_ms
    depth = Map.get(call, :depth, 1)

    with :ok <- check_depth(depth),
         :ok <- check_method(call.method),
         {:ok, uri} <- parse_url(call.url),
         :ok <- check_headers(Map.get(call, :headers) || []),
         {:ok, user} <- granted_user(call) do
      exchange_id = Keyword.get_lazy(opts, :exchange_id, &Uniq.UUID.uuid7/0)
      serve(call, uri, user, depth, exchange_id, deadline)
    end
  end

  defp check_depth(depth) do
    if depth >= Runner.max_call_depth() do
      {:error, "depth_exceeded", "calls nest deeper than #{Runner.max_call_depth()}"}
    else
      :ok
    end
  end

  # A fragment is never sent (RFC 9110 §7.1), so it is dropped. Userinfo
  # is refused: a call carries no credentials of its own (the forward-side
  # pipelines add them), and they would be recorded with the URL.
  defp parse_url(url) do
    case URI.new(url) do
      {:ok, %URI{userinfo: userinfo}} when is_binary(userinfo) ->
        Logger.warning("[ForwardCall] refused a URL with userinfo")
        {:error, "invalid_request", "the URL carries user:password@; a call holds no credentials"}

      {:ok, %URI{scheme: scheme, host: host} = uri}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        {:ok, %URI{uri | fragment: nil}}

      # The URL is not quoted: the message reaches the execution record and
      # the logs, and a step may have resolved a credential into it.
      _ ->
        {:error, "connection", "the call's URL is not an http or https URL with a host"}
    end
  end

  # The method goes into the request line as it is: only a known one is
  # sent, whoever the caller (the Request plugin checks it at save too).
  @methods ~w(GET POST PUT PATCH DELETE HEAD OPTIONS)

  defp check_method(method) when method in @methods, do: :ok

  defp check_method(method) do
    Logger.warning("[ForwardCall] refused method #{inspect(method)}")
    {:error, "invalid_request", "the method #{inspect(method)} is not one a call may use"}
  end

  # A header value comes from a template resolved against the exchange, so
  # it may carry what a client sent. A CR, LF or NUL in it would end the
  # field line and start another the call never meant to send (a second
  # depth header among them), so the call is refused, not cleaned.
  # A name must be a token too (RFC 9110 §5.1): a `:` or a space in it
  # would split the field differently at the door.
  defp check_headers(headers) do
    case Enum.find(headers, fn {name, value} ->
           not H1Grammar.token?(name) or unsafe?(value)
         end) do
      nil ->
        :ok

      {name, _value} ->
        Logger.warning(
          "[ForwardCall] refused header #{inspect(name)}: not a token, or a value with CR, LF or NUL"
        )

        {:error, "invalid_request",
         "the header #{inspect(name)} is not a field name, or holds a line break or NUL"}
    end
  end

  defp unsafe?(text) when is_binary(text), do: String.contains?(text, ["\r", "\n", <<0>>])
  defp unsafe?(_text), do: true

  # A grant removed after the step was saved fails the call (FR-045a).
  defp granted_user(call) do
    case ProxyUser.fetch_granted_proxy_user(call.tenant_id, call.proxy_user_id) do
      {:ok, user} ->
        {:ok, user}

      {:error, :not_found} ->
        Logger.warning(
          "[ForwardCall] proxy user #{inspect(call.proxy_user_id)} of tenant " <>
            "#{call.tenant_id} is not granted to pipelines"
        )

        {:error, "not_found", "the proxy user is not granted to pipelines"}
    end
  end

  # The forward door's auth_info for a proxy user (`Authenticator`), with the
  # method the call is recorded under.
  defp auth_info(user, tenant_id) do
    %{
      method: "pipeline",
      ip: @client_ip,
      tenant_id: tenant_id,
      display_name: user.display_name,
      proxy_user_id: user.id,
      mock_version: user.mock_version,
      spy_version: user.spy_version,
      compiled_pipelines_version: user.compiled_pipelines_version
    }
  end

  defp serve(call, uri, user, depth, exchange_id, deadline) do
    case :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false, backlog: 1]) do
      {:ok, listen} ->
        try do
          serve_on(listen, call, uri, user, depth, exchange_id, deadline)
        after
          :gen_tcp.close(listen)
        end

      {:error, reason} ->
        Logger.error("[ForwardCall] could not open the call's socket: #{inspect(reason)}")
        {:error, "unavailable", "could not open a socket for the call: #{inspect(reason)}"}
    end
  end

  defp serve_on(listen, call, uri, user, depth, exchange_id, deadline) do
    with {:ok, port} <- listen_port(listen),
         ref = make_ref(),
         {:ok, handler} <- start_handler(listen, call, uri, user, exchange_id, ref, deadline) do
      monitor = Process.monitor(handler)

      result =
        with {:ok, socket} <- connect(port, deadline) do
          try do
            exchange(socket, request_bytes(call, uri, depth), deadline)
          after
            :gen_tcp.close(socket)
          end
        end

      finish(result, handler, monitor, ref, {exchange_id, call.method}, deadline)
    end
  end

  defp listen_port(listen) do
    case :inet.port(listen) do
      {:ok, port} ->
        {:ok, port}

      {:error, reason} ->
        Logger.error("[ForwardCall] the call's socket has no port: #{inspect(reason)}")
        {:error, "unavailable", "the call's socket has no port: #{inspect(reason)}"}
    end
  end

  # The handler is linked to the caller: a step stopped at its timeout (the
  # runner kills its task) takes the handler and its upstream exchange with
  # it. `finish/6` unlinks before it kills a handler itself.
  defp start_handler(listen, call, uri, user, exchange_id, ref, deadline) do
    handler_opts = [
      tenant_id: call.tenant_id,
      client_ip: @client_ip,
      auth_info: auth_info(user, call.tenant_id),
      upstream_scheme: String.to_existing_atom(uri.scheme),
      forward_call: %{
        exchange_id: exchange_id,
        parent_exchange_id: Map.get(call, :parent_exchange_id),
        secret_token: Map.get(call, :secret_token),
        report: {self(), ref}
      }
    ]

    caller = self()

    # The handler links itself first: if the caller is already gone, only
    # the handler goes down.
    case Task.Supervisor.start_child(ReactiveProxy.TaskSupervisor, fn ->
           Process.link(caller)
           handle(listen, handler_opts, remaining(deadline))
         end) do
      {:ok, handler} ->
        {:ok, handler}

      {:error, reason} ->
        Logger.error("[ForwardCall] could not start the call's handler: #{inspect(reason)}")
        {:error, "unavailable", "could not start the call's handler: #{inspect(reason)}"}
    end
  end

  defp handle(listen, opts, timeout) do
    case :gen_tcp.accept(listen, timeout) do
      {:ok, socket} ->
        H1PoolForwarder.handle_connection(socket, opts)

      {:error, reason} ->
        Logger.warning("[ForwardCall] the call's connection never arrived: #{inspect(reason)}")
    end
  end

  defp connect(port, deadline) do
    case :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], remaining(deadline)) do
      {:ok, socket} ->
        {:ok, socket}

      {:error, reason} ->
        Logger.error("[ForwardCall] could not connect the call's socket: #{inspect(reason)}")
        {:error, "unavailable", "could not connect the call's socket: #{inspect(reason)}"}
    end
  end

  defp exchange(socket, bytes, deadline) do
    case :gen_tcp.send(socket, bytes) do
      :ok ->
        read_to_close(socket, [], 0, deadline)

      {:error, reason} ->
        Logger.warning("[ForwardCall] could not send the call: #{inspect(reason)}")
        {:error, "connection", "the call could not be sent: #{inspect(reason)}"}
    end
  end

  defp read_to_close(socket, acc, size, deadline) do
    case remaining(deadline) do
      0 ->
        {:error, "timeout", "no complete response within the step's timeout"}

      wait ->
        case :gen_tcp.recv(socket, 0, wait) do
          {:ok, data} when size + byte_size(data) > @max_response_bytes + 65_536 ->
            {:error, "connection", "the response is larger than #{@max_response_bytes} bytes"}

          {:ok, data} ->
            read_to_close(socket, [acc | data], size + byte_size(data), deadline)

          {:error, :closed} ->
            {:read, IO.iodata_to_binary(acc)}

          {:error, :timeout} ->
            {:error, "timeout", "no complete response within the step's timeout"}

          {:error, reason} ->
            Logger.warning("[ForwardCall] reading the response failed: #{inspect(reason)}")
            {:error, "connection", "reading the response failed: #{inspect(reason)}"}
        end
    end
  end

  # The handler's failure report, when it sent one, is the result: the
  # bytes it wrote are the proxy's own answer for a client. It reports
  # before it answers, so once it has exited the report is in the mailbox.
  defp finish(result, handler, monitor, ref, {exchange_id, method}, deadline) do
    # Even past the deadline the handler gets a moment, so a failure report
    # it is about to send still arrives.
    wait = min(max(remaining(deadline), @handler_min_grace_ms), @handler_exit_grace_ms)

    exited? =
      receive do
        {:DOWN, ^monitor, :process, ^handler, _reason} -> true
      after
        wait -> false
      end

    unless exited? do
      log_handler_kill(result, wait, exchange_id)
      Process.demonitor(monitor, [:flush])
      Process.unlink(handler)
      Process.exit(handler, :kill)
    end

    report =
      receive do
        {^ref, :forward_failure, type, message} -> {:error, type, message}
      after
        0 -> nil
      end

    flush_reports(ref)

    case {report, result} do
      {{:error, _, _} = error, _} -> error
      {nil, {:read, bytes}} -> parse_response(bytes, exchange_id, method)
      {nil, error} -> error
    end
  end

  # With the response read, the handler should have closed: still running,
  # it may be mid-recording, and killing it can leave the call's exchange
  # row incomplete. After a timeout or a failed read it is expected to be
  # still waiting on its upstream.
  defp log_handler_kill({:read, _bytes}, wait, exchange_id) do
    Logger.warning(
      "[ForwardCall] the call's handler had not exited #{wait} ms after the response; " <>
        "killed (exchange #{exchange_id})"
    )
  end

  defp log_handler_kill(_result, _wait, exchange_id) do
    Logger.debug(
      "[ForwardCall] stopped the handler of a call that did not complete (exchange #{exchange_id})"
    )
  end

  defp flush_reports(ref) do
    receive do
      {^ref, :forward_failure, _type, _message} -> flush_reports(ref)
    after
      0 -> :ok
    end
  end

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  ## The request

  defp request_bytes(call, uri, depth) do
    body = Map.get(call, :body) || <<>>
    headers = Map.get(call, :headers) || []

    framing =
      [
        {"host", authority(uri)},
        {@depth_header, Integer.to_string(depth)},
        {"connection", "close"}
      ] ++ content_length(call.method, body)

    # The proxy's framing first: a reader that takes the first field of a
    # name (`call_depth/1`) reads the proxy's.
    lines =
      Enum.map(framing ++ own_headers(headers), fn {name, value} ->
        [name, ": ", value, "\r\n"]
      end)

    IO.iodata_to_binary([
      call.method,
      " ",
      URI.to_string(uri),
      " HTTP/1.1\r\n",
      lines,
      "\r\n",
      body
    ])
  end

  # The step's headers, without the ones this module frames the call with.
  @framing_headers ~w(host content-length transfer-encoding connection proxy-connection
                      proxy-authorization te upgrade) ++ [@depth_header]

  @doc """
  The headers the call is framed with, which a caller's headers never
  set: dropped here whatever the caller sends, and refused by the Request
  plugin at save.
  """
  @spec framing_headers() :: [String.t()]
  def framing_headers, do: @framing_headers

  defp own_headers(headers) do
    Enum.reject(headers, fn {name, _value} -> String.downcase(name) in @framing_headers end)
  end

  defp content_length(method, <<>>) when method in ["GET", "HEAD", "DELETE", "OPTIONS"], do: []
  defp content_length(_method, body), do: [{"content-length", Integer.to_string(byte_size(body))}]

  defp authority(%URI{host: host, port: port, scheme: scheme}) do
    host = if String.contains?(host, ":"), do: "[#{host}]", else: host

    case {scheme, port} do
      {"http", 80} -> host
      {"https", 443} -> host
      {_scheme, port} -> "#{host}:#{port}"
    end
  end

  ## The response

  defp parse_response(bytes, exchange_id, method) do
    with {:ok, status, headers, rest} <- parse_head(bytes),
         {:ok, body} <- response_body(method, status, headers, rest) do
      {:ok, %{status: status, headers: headers, body: body, exchange_id: exchange_id}}
    else
      {:error, reason} ->
        Logger.warning("[ForwardCall] unreadable response: #{inspect(reason)}")
        {:error, "connection", "the response could not be read: #{inspect(reason)}"}
    end
  end

  # Interim (1xx) responses are skipped; the call never asks for one, but an
  # upstream may send `103 Early Hints`.
  defp parse_head(bytes) do
    case :erlang.decode_packet(:http_bin, bytes, []) do
      {:ok, {:http_response, _version, status, _reason}, rest} ->
        case parse_headers(rest, []) do
          {:ok, _headers, rest} when status in 100..199 -> parse_head(rest)
          {:ok, headers, rest} -> {:ok, status, headers, rest}
          error -> error
        end

      {:ok, other, _rest} ->
        {:error, {:not_a_response, other}}

      {:more, _} ->
        {:error, :incomplete_head}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp parse_headers(bytes, acc) do
    case :erlang.decode_packet(:httph_bin, bytes, []) do
      {:ok, {:http_header, _, name, _, value}, rest} ->
        parse_headers(rest, [{header_name(name), value} | acc])

      {:ok, :http_eoh, rest} ->
        {:ok, Enum.reverse(acc), rest}

      {:ok, {:http_error, line}, _rest} ->
        {:error, {:bad_header, line}}

      {:more, _} ->
        {:error, :incomplete_head}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp header_name(name) when is_atom(name), do: Atom.to_string(name)
  defp header_name(name), do: name

  # A response to HEAD, and a 204 or 304, has no body whatever its
  # `content-length` says (RFC 9110 §6.4.1): that length is the entity's.
  defp response_body("HEAD", _status, _headers, _rest), do: {:ok, <<>>}
  defp response_body(_method, status, _headers, _rest) when status in [204, 304], do: {:ok, <<>>}
  defp response_body(_method, _status, headers, rest), do: parse_body(headers, rest)

  defp parse_body(headers, rest) do
    cond do
      chunked?(headers) ->
        case H1ChunkedDecoder.feed(H1ChunkedDecoder.new(unwrap: true), rest) do
          {:done, decoded, _leftover, _trailers} -> {:ok, decoded}
          {:more, _decoded, _decoder} -> {:error, :incomplete_chunked_body}
          {:error, reason} -> {:error, reason}
        end

      content_length_of(headers) == :invalid ->
        {:error, :invalid_content_length}

      length = content_length_of(headers) ->
        if byte_size(rest) >= length,
          do: {:ok, binary_part(rest, 0, length)},
          else: {:error, :incomplete_body}

      true ->
        {:ok, rest}
    end
    |> within_cap()
  end

  defp within_cap({:ok, body}) when byte_size(body) > @max_response_bytes,
    do: {:error, :response_too_large}

  defp within_cap(result), do: result

  # Chunked when the last transfer coding, across every field, is exactly
  # `chunked` (RFC 9112 §6.3), not when the word appears in one.
  defp chunked?(headers) do
    headers
    |> Enum.filter(fn {name, _value} -> String.downcase(name) == "transfer-encoding" end)
    |> Enum.flat_map(fn {_name, value} -> String.split(value, ",") end)
    |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
    |> Enum.reject(&(&1 == ""))
    |> List.last()
    |> Kernel.==("chunked")
  end

  # Every `content-length` must agree (RFC 9110 §8.6): lengths that differ
  # are no length the body can be read by.
  defp content_length_of(headers) do
    lengths =
      for {name, value} <- headers, String.downcase(name) == "content-length" do
        value |> String.split(",") |> Enum.map(&String.trim/1)
      end
      |> List.flatten()
      |> Enum.uniq()

    case lengths do
      [] ->
        nil

      [one] ->
        case Integer.parse(one) do
          {n, ""} when n >= 0 -> n
          _ -> :invalid
        end

      _differ ->
        :invalid
    end
  end
end
