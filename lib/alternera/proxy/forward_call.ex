defmodule Alternera.Proxy.ForwardCall do
  @moduledoc """
  A pipeline's Request step calls the forward side as a client,
  in process (FR-045, FR-045a).

  The call is served by the forward door's own handler,
  `Streaming.H1PoolForwarder.handle_connection/2`, on a private loopback
  socket pair: this module listens on `127.0.0.1:0`, the handler accepts the
  one connection, and the request is written to the other end as a client
  of the forward port would write it. The handler closes first, after the
  one request; the call then closes its end with a reset, so the pair
  leaves no TIME_WAIT behind to use up the ephemeral ports (`connect/2`).
  Everything the forward side does to a
  client's request therefore happens to the call too, in the same code:
  forward-side pipelines matched on the host and the client (they add
  the called service's credentials, FR-047), mocks and spies, request and
  response body steps, the tenant's outbound protocols and the SSRF guard
  at the dial (FR-043), the H1 pool, and the recording.

  The forward port is not involved: no listener, no Authenticator, no
  tenant connection slot, no `SelfLoopGuard` exemption. The handler is
  started pre-authenticated, as the CONNECT tunnel starts it, with an
  `auth_info` built from the granted client (`method: "pipeline"`).
  The caller of the exchange that made the call, when one signed in, rides
  along as its `on_behalf_of` (`Proxy.ClientIdentityToken.on_behalf_of/1`):
  the forward side's pipelines, conditions and templates see the
  client the call is made as, and a Pass client identity step names the original
  client with that user in `act`.

  A plugin's call to a name it claims (`Alternera.ReservedUpstreams`)
  comes this way with `upstream:` in place of `as_client_id`: the plugin's
  id, the `protocol` its processes speak (`:http1` or `:http2`) and
  `headers` written into the head as it leaves (a token, say). It acts as no
  client, so no client's mock or spy pins apply, and it is recorded
  under the plugin's name. While its target is still that name, the
  handler dials it where the plugin says (`SsrfProtection.resolve_upstream/4`
  with `:reserved`), speaks that protocol whatever the tenant's outbound
  settings or a Configuration step say, and adds the headers, which no
  pipeline step and no recording sees. A forward pipeline that moves the
  call elsewhere makes it an ordinary request, without any of that.

  What the handler is told through its `:forward_call` option:

    * `exchange_id` — the id the call's exchange is recorded under, minted
      here so the step can link to it (FR-050);
    * `parent_exchange_id` — the exchange whose pipeline made the call,
      written to the call's row;
    * `made_by` — that pipeline's id, which the call is counted under for
      alert rules on the calls a pipeline made (`CallCounts`);
    * `trace_id`, `trace_flags`, `tracestate` — the trace the call joins
      (`Proxy.TraceContext`): its parent's, at every depth. The handler takes
      it ahead of a `traceparent` in the call's own headers. With
      `send_traceparent?` the call also carries it on the wire (see
      `trace_headers/3`);
    * `secret_token` — the parent exchange's token, which the secret
      references the step wrote into the call are stamped with: the call's
      exchange takes it as its own, so they resolve at its upstream write
      (`Pipelines.WireSecrets`);
    * `outside_trace` — the trace came from outside the proxy (a queue
      message's `traceparent`, or that of the request the call is made for): in a simulation's trace the call is not the
      run's own (`Proxy.Simulated`)
    * `no_bypass` — a source trigger's message run (`Pipelines.Triggers.MessageRun`):
      no pipeline of the call's exchange bypasses a body it cannot take, and
      none continues past such a refusal (`Pipelines.Runner`'s `no_bypass?`);
    * `report` — where the handler sends the error type when it fails the
      request with nothing to answer, so a timeout or a refused dial reaches
      the step as such and not as a 502 (FR-055). The forward retry policy is
      off for a call: the step retries (one level). The same channel says
      whether the forward side renewed an Authorize step's token after a
      `401` (`Proxy.AuthRenewal`); the response carries it as
      `auth_renewal`, and a Request step with `authorize` does not renew
      the token once more.

  The handler serves one request and closes, because it was started with
  `:forward_call`. The call carries no `Connection` header: the forward door
  strips one before the upstream write anyway, and one written here would
  only be recorded on the call's exchange as if the step had asked for it.
  The response is read to the close: into a spool (`Proxy.BodySpool`,
  record `"<exchange>-held-call-raw"`), in memory up to the tenant's spool
  threshold, past it in the body storage directory. A
  response read into a file comes back with its body as a file too
  (`Plugin.Body`, `"<exchange>-held-call"`), which the caller releases;
  a smaller one as a binary. The body is bounded by the caller's `:cap`
  (bytes, or `:infinity`; the Request step passes its pipeline's body
  limit for a whole-body target), else `max_response_bytes/0`.
  """

  require Logger

  alias Alternera.Accounts.Client
  alias Alternera.HeaderUtils
  alias Alternera.Plugin.Body
  alias Alternera.Proxy.BodySpool
  alias Alternera.Proxy.DraftCall
  alias Alternera.Proxy.GrantedClients
  alias Alternera.Proxy.Interceptors.PipelineHook
  alias Alternera.Proxy.SiteCache
  alias Alternera.Proxy.Streaming.{H1ChunkedDecoder, H1Grammar, H1PoolForwarder}
  alias Alternera.Proxy.TraceContext
  alias Alternera.ReservedUpstreams
  alias Alternera.Settings

  @typedoc """
  A plugin's call to a name it claims: see the moduledoc.
  """
  @type upstream :: %{
          required(:plugin) => String.t(),
          required(:protocol) => :http1 | :http2,
          optional(:headers) => [{String.t(), String.t()}]
        }

  @typedoc "One call, as the Request step builds it. One of `as_client_id` and `upstream`."
  @type call :: %{
          required(:method) => String.t(),
          required(:url) => String.t(),
          required(:tenant_id) => String.t(),
          optional(:as_client_id) => String.t(),
          optional(:upstream) => upstream(),
          required(:timeout_ms) => pos_integer(),
          optional(:headers) => [{String.t(), String.t()}],
          optional(:body) => binary() | Body.t(),
          optional(:parent_exchange_id) => String.t() | nil,
          optional(:made_by) => String.t() | nil,
          optional(:trace_id) => String.t() | nil,
          optional(:trace_flags) => 0..255 | nil,
          optional(:tracestate) => String.t() | nil,
          optional(:redact_credentials) => boolean(),
          optional(:send_traceparent?) => boolean(),
          optional(:secret_token) => String.t() | nil,
          optional(:on_behalf_of) => map() | nil,
          optional(:client_key_exchange) => String.t() | nil,
          optional(:depth) => non_neg_integer(),
          optional(:record_exchange) => boolean() | {:unless_empty_receive, module()},
          optional(:candidates) => [map()],
          optional(:no_bypass) => boolean(),
          optional(:outside_trace) => boolean(),
          optional(:as_own_user) => boolean(),
          optional(:request_draft) => String.t() | nil,
          optional(:open_draft) => struct() | nil,
          optional(:draft_call) => DraftCall.draft() | nil,
          optional(:without_pipeline) => %{id: String.t(), name: String.t()} | nil,
          optional(:in_app) => boolean(),
          optional(:door) => :forward | {:site, map()} | :no_site
        }

  @type response :: %{
          required(:status) => 100..599,
          required(:headers) => [{String.t(), String.t()}],
          required(:body) => binary(),
          required(:exchange_id) => String.t(),
          optional(:auth_renewal) => :renewed | :failed
        }

  @type error_type :: String.t()

  @doc """
  The call, or its error type and message (see the moduledoc). An error
  after the handler took the call carries the exchange it was recorded
  under (`exchange_id`): the call reached the forward side, so its row,
  and the pipelines that ran on it, say what happened there. A
  `forward_pipeline_failed` also carries the `status` and `headers` of the
  error answer the forward side made for the failed pipeline.
  """
  @callback request(call(), keyword()) ::
              {:ok, response()}
              | {:error, error_type(), String.t()}
              | {:error, error_type(), String.t(),
                 %{
                   required(:exchange_id) => String.t(),
                   optional(:status) => 100..599,
                   optional(:headers) => [{String.t(), String.t()}]
                 }}

  @behaviour __MODULE__

  # The address the call's exchange is recorded from: the proxy itself.
  @client_ip "127.0.0.1"

  # The request header that carries a call's depth across a hop (FR-056).
  # Both doors read it into the exchange's starting call depth and strip it
  # before forwarding.
  @depth_header "alternera-depth"

  # The headers this module frames the call with, which a step's headers
  # never set. `alternera-draft` (`Proxy.DraftCall`) is among them: a call
  # carries the draft of the request that makes it, never one a step names.
  @framing_headers ~w(host content-length transfer-encoding connection proxy-connection
                      proxy-authorization te upgrade) ++ [@depth_header, "alternera-draft"]

  # What a plugin's upstream headers may not name: those, and keep-alive,
  # the other connection-specific field HTTP/2 refuses.
  @upstream_refused @framing_headers ++ ["keep-alive"]

  # A response read into a step is held whole; this bounds it unless the
  # caller passes its own `:cap`.
  @max_response_bytes 16 * 1024 * 1024

  # The most of a spooled response read back to find its head.
  @head_window 131_072

  # How long the handler may take to close after the response is read, for
  # its failure report to arrive.
  @handler_exit_grace_ms 1_000

  # The least it is given, even when the call's deadline has passed.
  @handler_min_grace_ms 100

  # How long before the call's own deadline the forward side's pipelines
  # must be done (`handler_deadline/2`), at most: a tenth of the call's
  # time below this.
  @handler_reserve_ms 250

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
         :ok <- check_method(call.method, Map.get(call, :in_app) == true),
         {:ok, uri} <- parse_url(call.url),
         :ok <- check_headers(Map.get(call, :headers) || []),
         {:ok, call} <- check_upstream(call, uri),
         {:ok, user} <- granted_user(call) do
      exchange_id = Keyword.get_lazy(opts, :exchange_id, &Uniq.UUID.uuid7/0)

      read = %{
        cap: Keyword.get(opts, :cap, @max_response_bytes),
        spool: [
          exchange_id: exchange_id,
          threshold: Settings.get_spool_threshold_bytes(call.tenant_id),
          tenant_id: call.tenant_id,
          url: call.url,
          content_type: nil
        ]
      }

      serve(call, uri, user, depth, exchange_id, deadline, read)
    end
  end

  defp check_depth(depth) do
    if depth >= PipelineHook.max_call_depth() do
      {:error, "depth_exceeded", "calls nest deeper than #{PipelineHook.max_call_depth()}"}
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

  # The app's own send (`Proxy.ReplayExecutor`) may be a TRACE, as one through
  # the listener may.
  defp check_method(method, _in_app?) when method in @methods, do: :ok
  defp check_method("TRACE", true = _in_app?), do: :ok

  defp check_method(method, _in_app?) do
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

  # A plugin's call goes only to a name that plugin claims, and its headers
  # get the check a step's do, their names lower-cased for the H2 bridge.
  # They are written ahead of everything else in the head, so none may be
  # one the call is framed with: a second content-length or
  # transfer-encoding would frame the request two ways, and a
  # connection-specific field is a protocol error on the H2 bridge. The
  # call's own headers may not carry one of them: the plugin's value is the
  # one that leaves.
  defp check_upstream(%{upstream: upstream} = call, uri) do
    with %{plugin: plugin, protocol: protocol}
         when is_binary(plugin) and protocol in [:http1, :http2] <- upstream,
         {:ok, %{id: ^plugin}} <- ReservedUpstreams.owner(uri.host),
         {:ok, headers} <- upstream_headers(Map.get(upstream, :headers) || []),
         :ok <- check_headers(headers),
         :ok <- check_not_framing(headers),
         :ok <- check_not_overridden(Map.get(call, :headers) || [], headers) do
      {:ok, %{call | upstream: Map.put(upstream, :headers, headers)}}
    else
      {:error, _type, _message} = error ->
        error

      _other ->
        # Not the map itself: its headers may hold a token.
        plugin = if is_map(upstream), do: Map.get(upstream, :plugin)

        Logger.warning(
          "[ForwardCall] refused a plugin call: #{inspect(plugin)} does not claim " <>
            "#{inspect(uri.host)}, or its upstream is not a map with :http1 or :http2"
        )

        {:error, "invalid_request",
         "a plugin's call goes to a name the plugin claims, over :http1 or :http2"}
    end
  end

  defp check_upstream(call, _uri), do: {:ok, call}

  defp upstream_headers(headers) when is_list(headers) do
    if Enum.all?(headers, &match?({name, value} when is_binary(name) and is_binary(value), &1)) do
      {:ok, Enum.map(headers, fn {name, value} -> {HeaderUtils.entering_name(name), value} end)}
    else
      upstream_headers(:malformed)
    end
  end

  # Not the headers themselves: they may hold a token.
  defp upstream_headers(_headers) do
    Logger.warning(
      "[ForwardCall] refused a plugin call's upstream headers: not a list of {name, value} strings"
    )

    {:error, "invalid_request", "a plugin's upstream headers are a list of {name, value} strings"}
  end

  # Their names are lower-cased by now.
  defp check_not_framing(headers) do
    case Enum.find(headers, fn {name, _value} -> name in @upstream_refused end) do
      nil ->
        :ok

      {name, _value} ->
        Logger.warning("[ForwardCall] refused a plugin call's upstream header #{inspect(name)}")

        {:error, "invalid_request",
         "the header #{inspect(name)} frames the call; a plugin cannot set it"}
    end
  end

  defp check_not_overridden(headers, upstream_headers) do
    names = MapSet.new(upstream_headers, &elem(&1, 0))

    case Enum.find(headers, fn {name, _value} -> HeaderUtils.lower_in?(name, names) end) do
      nil ->
        :ok

      {name, _value} ->
        {:error, "invalid_request", "the header #{inspect(name)} is the plugin's to send"}
    end
  end

  # A plugin's call acts as no client.
  defp granted_user(%{in_app: true}), do: {:ok, :in_app}
  defp granted_user(%{upstream: %{plugin: plugin}}), do: {:ok, {:plugin, plugin}}

  # A run of an Async step made as the user its exchange signed in as
  # (`Pipelines.AsyncRun`): that user needs no grant, since the pipeline
  # chooses nobody to act as. Only code sets `:as_own_user`, with the id
  # read from the exchange; a plugin's call never carries it
  # (`Pipelines.OutboundCall.request/3` builds its own).
  defp granted_user(%{as_own_user: true} = call) do
    case Client.fetch_active_client(call.tenant_id, call.as_client_id) do
      {:ok, user} ->
        {:ok, user}

      {:error, :not_found} ->
        Logger.warning(
          "[ForwardCall] client #{inspect(call.as_client_id)} of tenant " <>
            "#{call.tenant_id} is not an active user of the tenant"
        )

        {:error, "not_found", "the client is not an active user of the tenant"}
    end
  end

  # A grant removed after the step was saved fails the call (FR-045a). The
  # grant is checked on every call against a per-node cache
  # (`GrantedClients`): a revocation drops this node's entry at once;
  # another node's entry stands until its `auth_cache_ttl_ms` runs out.
  defp granted_user(call) do
    case GrantedClients.fetch(call.tenant_id, call.as_client_id) do
      {:ok, user} ->
        {:ok, user}

      {:error, :not_found} ->
        Logger.warning(
          "[ForwardCall] client #{inspect(call.as_client_id)} of tenant " <>
            "#{call.tenant_id} is not granted to pipelines"
        )

        {:error, "not_found", "the client is not granted to pipelines"}
    end
  end

  # The forward door's auth_info for a client (`Authenticator`), with the
  # method the call is recorded under and the environment of the exchange
  # that made it. A call that carries an auth profile's
  # token (`redact_credentials`, a Request step with `authorize`) is recorded
  # with its credentials redacted, as the token fetch itself is
  # (`Proxy.CredentialRedaction`). The client the call is made for, when
  # one signed in, is `on_behalf_of`.
  defp auth_info(:in_app, call) do
    method = if match?({:site, _}, Map.get(call, :door)), do: :reverse_site, else: "internal"

    %{
      method: method,
      ip: @client_ip,
      tenant_id: call.tenant_id,
      display_name: "Internal",
      client_id: nil,
      mock_version: nil,
      spy_version: nil
    }
    |> with_chosen_environment(call)
    |> with_request_draft(call)
    |> with_record_exchange(call)
  end

  defp auth_info({:plugin, plugin}, call) do
    %{
      method: "pipeline",
      redact_credentials: Map.get(call, :redact_credentials) == true,
      ip: @client_ip,
      tenant_id: call.tenant_id,
      display_name: "Plugin " <> plugin,
      client_id: nil
    }
    |> with_environment(call)
    |> with_on_behalf_of(Map.get(call, :on_behalf_of))
    |> with_record_exchange(call)
  end

  defp auth_info(user, call) do
    %{
      method: "pipeline",
      redact_credentials: Map.get(call, :redact_credentials) == true,
      ip: @client_ip,
      tenant_id: call.tenant_id,
      display_name: user.display_name,
      client_id: user.id,
      mock_version: user.mock_version,
      spy_version: user.spy_version
    }
    |> with_environment(call)
    |> with_on_behalf_of(Map.get(call, :on_behalf_of))
    |> with_record_exchange(call)
  end

  # The call runs in the environment of the exchange that made it, not the
  # client's own (`Proxy.RequestEnvironment.put/2` keeps it).
  defp with_environment(auth_info, call) do
    auth_info
    |> Map.merge(%{
      environment_id: Map.get(call, :environment_id),
      inherited_environment: true
    })
    |> with_request_draft(call)
  end

  defp with_chosen_environment(auth_info, %{environment: {:chosen, id}}),
    do: Map.put(auth_info, :chosen_environment, %{id: id})

  defp with_chosen_environment(auth_info, _call), do: auth_info

  defp with_request_draft(auth_info, %{request_draft: id}) when is_binary(id),
    do: Map.put(auth_info, :request_draft, id)

  # A pipeline with its unsaved edits, whole: the run, and the calls it makes,
  # see it as it was when it was sent.
  defp with_request_draft(auth_info, %{open_draft: %{id: _} = pipeline}),
    do: Map.put(auth_info, :open_draft, pipeline)

  # The draft the outer request's header named: its calls run it too.
  defp with_request_draft(auth_info, %{draft_call: %{} = draft}),
    do: DraftCall.carry(auth_info, draft)

  # A request for the platform a pipeline took over from (`Testing.OldPlatform`):
  # it is served as if that pipeline were not there.
  defp with_request_draft(auth_info, %{without_pipeline: %{id: _, name: _} = pipeline}),
    do: Map.put(auth_info, :without_pipeline, pipeline)

  defp with_request_draft(auth_info, _call), do: auth_info

  defp serve(call, uri, user, depth, exchange_id, deadline, read) do
    case :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false, backlog: 1]) do
      {:ok, listen} ->
        try do
          serve_on(listen, call, uri, user, depth, {exchange_id, read}, deadline)
        after
          :gen_tcp.close(listen)
        end

      {:error, reason} ->
        Logger.error("[ForwardCall] could not open the call's socket: #{inspect(reason)}")
        {:error, "unavailable", "could not open a socket for the call: #{inspect(reason)}"}
    end
  end

  defp serve_on(listen, call, uri, user, depth, {exchange_id, read}, deadline) do
    with {:ok, port} <- listen_port(listen),
         ref = make_ref(),
         {:ok, handler} <- start_handler(listen, call, uri, user, exchange_id, ref, deadline) do
      monitor = Process.monitor(handler)

      result =
        with {:ok, socket} <- connect(port, deadline) do
          try do
            exchange(socket, request_parts(call, uri, depth, exchange_id), deadline, read)
          after
            :gen_tcp.close(socket)
          end
        end

      finish(result, handler, monitor, ref, {exchange_id, call.method, read}, deadline)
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
      auth_info: auth_info(user, call),
      upstream_scheme: String.to_existing_atom(uri.scheme),
      reverse: reverse(call),
      forward_call: %{
        exchange_id: exchange_id,
        parent_exchange_id: Map.get(call, :parent_exchange_id),
        made_by: Map.get(call, :made_by),
        trace_id: Map.get(call, :trace_id),
        trace_flags: Map.get(call, :trace_flags),
        tracestate: Map.get(call, :tracestate),
        secret_token: Map.get(call, :secret_token),
        # The calling exchange's client key exchange, which the call's
        # exchange takes as its own: its socket is this loopback pair.
        client_key_exchange: Map.get(call, :client_key_exchange),
        # The parts the call carries its caller's stamped references in
        # (`Pipelines.SecretParts.of_call/4`): the call's exchange starts
        # with them. A call that does not say (one not made by a Request
        # step) may carry them anywhere in its request.
        secrets: Map.get(call, :secrets, :unknown),
        # A plugin's call to a name it claims: `H1PoolForwarder` compares the
        # name with where the request ends up.
        reserved: reserved(call, uri),
        report: if(Map.get(call, :in_app) != true, do: {self(), ref}),
        # When the forward side's pipelines must be done: before the call's
        # own deadline, so a step of theirs that runs long fails there, and
        # the call's exchange and its pipelines' executions are recorded,
        # instead of ending with the handler when the call gives up.
        deadline: handler_deadline(deadline, call.timeout_ms),
        # A trigger's run (`Pipelines.Triggers.Run`): the pipelines the
        # exchange runs in place of the ones its host matches.
        candidates: Map.get(call, :candidates),
        no_bypass: Map.get(call, :no_bypass) == true,
        outside_trace: Map.get(call, :outside_trace) == true,
        no_site: Map.get(call, :door) == :no_site,
        # The app chose the site for this host itself, so the handler does not
        # look it up among the sites served to clients.
        site_host: if(match?(%{door: {:site, _}}, call), do: HeaderUtils.lower_value(uri.host))
      }
    ]

    caller = self()

    # The handler links itself first: if the caller is already gone, only
    # the handler goes down.
    case Task.Supervisor.start_child(Alternera.TaskSupervisor, fn ->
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

  defp reverse(%{door: {:site, site}}), do: SiteCache.context(site, @client_ip)
  defp reverse(_call), do: nil

  @doc false
  # The forward side's deadline for a call that ends at `deadline` and was
  # given `timeout_ms`: `@handler_reserve_ms` earlier, or a tenth of the
  # call's time when that is less (`System.monotonic_time(:millisecond)`).
  @spec handler_deadline(integer(), pos_integer()) :: integer()
  def handler_deadline(deadline, timeout_ms),
    do: deadline - handler_reserve_ms(timeout_ms)

  # `:forward_call_handler_reserve_ms` is unset outside the tests, which
  # read it through `ScopedEnv` for their own process tree: a deadline test
  # gives its call a short time and the forward side a fixed reserve of it,
  # instead of a tenth, so the answer has room to arrive under load.
  defp handler_reserve_ms(timeout_ms) do
    case Alternera.ScopedEnv.get(:forward_call_handler_reserve_ms) do
      ms when is_integer(ms) and ms >= 0 -> min(ms, timeout_ms)
      _ -> min(@handler_reserve_ms, div(timeout_ms, 10))
    end
  end

  defp reserved(%{upstream: upstream}, uri) do
    %{
      plugin: upstream.plugin,
      host: ReservedUpstreams.normalize(uri.host),
      headers: upstream.headers,
      http2?: upstream.protocol == :http2
    }
  end

  defp reserved(_call, _uri), do: nil

  defp with_on_behalf_of(info, nil), do: info
  defp with_on_behalf_of(info, on_behalf_of), do: Map.put(info, :on_behalf_of, on_behalf_of)

  # A call made in an exchange that is not recorded (a trigger's run with
  # recording off) is not recorded either: the flag rides in `auth_info`,
  # where the forward door reads it (`H1PoolForwarder.record_exchange?/1`),
  # and the call's own calls take it from there (`OutboundCall`). A message
  # source's call may be recorded unless it is an empty receive
  # (`{:unless_empty_receive, source}`), which `Streaming.Recording` asks
  # the source once the answer is in.
  defp with_record_exchange(info, %{record_exchange: false}),
    do: Map.put(info, :record_exchange, false)

  defp with_record_exchange(info, %{record_exchange: {:unless_empty_receive, _source} = unless}),
    do: Map.put(info, :record_exchange, unless)

  defp with_record_exchange(info, _call), do: info

  defp handle(listen, opts, timeout) do
    case :gen_tcp.accept(listen, timeout) do
      {:ok, socket} ->
        H1PoolForwarder.handle_connection(socket, opts)

      {:error, reason} ->
        Logger.warning("[ForwardCall] the call's connection never arrived: #{inspect(reason)}")
    end
  end

  # The call's end of the pair closes with a reset, not a FIN
  # (`linger: {true, 0}`). The handler serves one request and closes first,
  # so a call that read its response has had the handler's FIN and has
  # nothing left to send; the reset takes the handler's socket from
  # FIN_WAIT_2 to closed, and no TIME_WAIT is left. An orderly close leaves
  # one per call for 60 s: past about 470 calls a second that fills the 28k
  # ephemeral ports, the kernel's port search slows as the table fills, and
  # `listen/2` fails with `:eaddrinuse`. The option is set here, not before
  # the close: with `exit_on_close` the socket is closed as the handler's
  # FIN arrives, and a linger set after that comes too late. A call that
  # gives up early resets a handler that `finish/6` stops anyway.
  defp connect(port, deadline) do
    opts = [:binary, active: false, linger: {true, 0}]

    case :gen_tcp.connect({127, 0, 0, 1}, port, opts, remaining(deadline)) do
      {:ok, socket} ->
        {:ok, socket}

      {:error, reason} ->
        Logger.error("[ForwardCall] could not connect the call's socket: #{inspect(reason)}")
        {:error, "unavailable", "could not connect the call's socket: #{inspect(reason)}"}
    end
  end

  # The head, then the body: a binary at once, a held body (`Plugin.Body`)
  # a chunk at a time, read as it is sent.
  defp exchange(socket, {head, body}, deadline, read) do
    case send_parts(socket, head, body) do
      :ok ->
        spool = BodySpool.open(Keyword.put(read.spool, :side, "call-raw"))

        case read_to_close(socket, spool, deadline, read.cap) do
          {:read, _spool} = done ->
            done

          {:error, type, message, spool} ->
            BodySpool.discard(spool)
            {:error, type, message}
        end

      {:error, reason} ->
        Logger.warning("[ForwardCall] could not send the call: #{inspect(reason)}")
        {:error, "connection", "the call could not be sent: #{inspect(reason)}"}
    end
  end

  defp send_parts(socket, head, body) when is_binary(body),
    do: :gen_tcp.send(socket, [head, body])

  # A held body's file is the caller's exchange's until its phase ends, so
  # it is there while the step runs; one that cannot be read fails the call
  # rather than the step's process.
  defp send_parts(socket, head, body) do
    [head]
    |> Stream.concat(Body.stream(body))
    |> Enum.reduce_while(:ok, fn part, :ok ->
      case :gen_tcp.send(socket, part) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  rescue
    error in File.Error ->
      Logger.error("[ForwardCall] could not read the call's body: #{Exception.message(error)}")
      {:error, {:body_unreadable, error.reason}}
  end

  # Errors carry the spool as it stands, for the caller to discard.
  defp read_to_close(socket, spool, deadline, cap) do
    case remaining(deadline) do
      0 ->
        {:error, "timeout", "no complete response within the step's timeout", spool}

      wait ->
        case :gen_tcp.recv(socket, 0, wait) do
          {:ok, data} ->
            read_more(socket, spool, data, deadline, cap)

          {:error, :closed} ->
            {:read, spool}

          {:error, :timeout} ->
            {:error, "timeout", "no complete response within the step's timeout", spool}

          {:error, reason} ->
            Logger.warning("[ForwardCall] reading the response failed: #{inspect(reason)}")
            {:error, "connection", "reading the response failed: #{inspect(reason)}", spool}
        end
    end
  end

  # The head is allowed 64 KiB past the body's cap.
  defp read_more(socket, spool, data, deadline, cap) do
    if cap != :infinity and BodySpool.size(spool) + byte_size(data) > cap + 65_536 do
      {:error, "response_too_large", "the response is larger than #{cap} bytes", spool}
    else
      case BodySpool.feed(spool, data) do
        {:ok, spool} ->
          read_to_close(socket, spool, deadline, cap)

        {:error, cause, _recovered} ->
          {:error, "unavailable", not_held(cause), spool}
      end
    end
  end

  # The handler's failure report, when it sent one, is the result: the
  # bytes it wrote are the proxy's own answer for a client. It reports
  # before it answers, so once it has exited the report is in the mailbox.
  defp finish(result, handler, monitor, ref, {exchange_id, method, read}, deadline) do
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
        {^ref, :forward_failure, type, message, details} -> {:error, type, message, details}
      after
        0 -> nil
      end

    renewal = auth_renewal(ref)
    flush_reports(ref)

    case {report, result} do
      {{:error, _, _, _} = error, {:read, spool}} ->
        BodySpool.discard(spool)
        with_exchange(error, exchange_id)

      {{:error, _, _, _} = error, _} ->
        with_exchange(error, exchange_id)

      {nil, {:read, spool}} ->
        spool
        |> read_response(exchange_id, method, read)
        |> with_auth_renewal(renewal)
        |> with_exchange(exchange_id)

      {nil, error} ->
        with_exchange(error, exchange_id)
    end
  end

  # The handler took the call, so a failure from here on has an exchange:
  # the step links to it as it links to a response's.
  defp with_exchange({:error, type, message}, exchange_id),
    do: {:error, type, message, %{exchange_id: exchange_id}}

  defp with_exchange({:error, type, message, details}, exchange_id) when is_map(details),
    do: {:error, type, message, Map.put(details, :exchange_id, exchange_id)}

  defp with_exchange(result, _exchange_id), do: result

  # Whether the forward side renewed the token of an Authorize step on the
  # call's host after a 401 (`:renewed`), or could not (`:failed`): the
  # Request step does not renew it once more then. The handler sends it
  # before it writes the response, and `finish/6` reads it only once the
  # handler is down (or killed), so it is in the mailbox by then and
  # `after 0` cannot miss it (`ForwardCallAuthRenewalTest`).
  defp auth_renewal(ref) do
    receive do
      {^ref, :auth_renewal, outcome} -> outcome
    after
      0 -> nil
    end
  end

  defp with_auth_renewal({:ok, response}, outcome) when not is_nil(outcome),
    do: {:ok, Map.put(response, :auth_renewal, outcome)}

  defp with_auth_renewal(result, _outcome), do: result

  # With the response read, the handler should have closed: still running,
  # it may be mid-recording, and killing it can leave the call's exchange
  # row incomplete. After a timeout or a failed read it is expected to be
  # still waiting on its upstream.
  defp log_handler_kill({:read, _spool}, wait, exchange_id) do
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
      {^ref, :forward_failure, _type, _message, _details} -> flush_reports(ref)
      {^ref, :auth_renewal, _outcome} -> flush_reports(ref)
    after
      0 -> :ok
    end
  end

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  ## The request

  defp request_parts(call, uri, depth, exchange_id) do
    body = Map.get(call, :body) || <<>>
    {headers, trace_headers} = trace_headers(call, Map.get(call, :headers) || [], exchange_id)

    framing =
      [
        {"host", authority(uri)},
        {@depth_header, Integer.to_string(depth)}
      ] ++ content_length(call.method, body)

    # The proxy's framing first: a reader that takes the first field of a
    # name (`call_depth/1`) reads the proxy's.
    lines =
      Enum.map(framing ++ own_headers(headers) ++ trace_headers, fn {name, value} ->
        [name, ": ", value, "\r\n"]
      end)

    head =
      IO.iodata_to_binary([call.method, " ", URI.to_string(uri), " HTTP/1.1\r\n", lines, "\r\n"])

    {head, unwrap(body)}
  end

  # The fields the proxy writes when it sends the trace on.
  @trace_fields ~w(traceparent tracestate)

  # Sending the trace on (spec 054 FR-011, opt-in): `traceparent` with the
  # call's trace and, as its parent-id, the right-most 8 bytes of the call's
  # own exchange id (`TraceContext.traceparent/3`), so a backend's log of it
  # leads back to the call's row; an adopted trace's flags and `tracestate`
  # unchanged, `01` (sampled: the call is recorded) for one the proxy
  # started. The proxy owns the two fields then: the step's own are dropped.
  # Off, the step's headers go as written.
  defp trace_headers(%{send_traceparent?: true, trace_id: trace_id} = call, headers, exchange_id)
       when is_binary(trace_id) do
    case TraceContext.traceparent(trace_id, exchange_id, Map.get(call, :trace_flags) || 1) do
      :error ->
        Logger.warning(
          "[ForwardCall] call #{exchange_id} sent without traceparent: its id has a zero parent-id"
        )

        {headers, []}

      {:ok, traceparent} ->
        tracestate =
          case Map.get(call, :tracestate) do
            value when is_binary(value) and value != "" -> [{"tracestate", value}]
            _ -> []
          end

        {Enum.reject(headers, fn {name, _} -> HeaderUtils.lower_in?(name, @trace_fields) end),
         [{"traceparent", traceparent} | tracestate]}
    end
  end

  defp trace_headers(_call, headers, _exchange_id), do: {headers, []}

  defp unwrap({:inline, body}), do: body
  defp unwrap(body), do: body

  @doc """
  The headers the call is framed with, which a caller's headers never
  set: dropped here whatever the caller sends, and refused by the Request
  plugin at save.
  """
  @spec framing_headers() :: [String.t()]
  def framing_headers, do: @framing_headers

  defp own_headers(headers) do
    Enum.reject(headers, fn {name, _value} -> HeaderUtils.lower_in?(name, @framing_headers) end)
  end

  defp content_length(method, body) do
    size = if is_binary(body), do: byte_size(body), else: Body.size(body)

    if size == 0 and method in ["GET", "HEAD", "DELETE", "OPTIONS"],
      do: [],
      else: [{"content-length", Integer.to_string(size)}]
  end

  defp authority(%URI{host: host, port: port, scheme: scheme}) do
    host = if String.contains?(host, ":"), do: "[#{host}]", else: host

    case {scheme, port} do
      {"http", 80} -> host
      {"https", 443} -> host
      {_scheme, port} -> "#{host}:#{port}"
    end
  end

  ## The response

  # A response read into memory is parsed whole; one read into a file has
  # its head parsed from the file's start and its body taken from the file
  # by its framing into a spool of its own. The raw file goes either way.
  defp read_response(spool, exchange_id, method, read) do
    case BodySpool.to_body(spool) do
      {:ok, {:inline, bytes}} ->
        case parse_response(bytes, exchange_id, method) do
          {:ok, %{body: body}} when byte_size(body) > read.cap ->
            {:error, "response_too_large", "the response is larger than #{read.cap} bytes"}

          result ->
            result
        end

      {:ok, {:file, _path, _size} = raw} ->
        result = read_spooled(raw, exchange_id, method, read)
        Body.release(raw)
        result

      {:error, :spool_failed} ->
        {:error, "unavailable", "the response could not be held: spool failed"}
    end
  end

  defp read_spooled(raw, exchange_id, method, read) do
    prefix = Body.read_prefix(raw, @head_window)

    with {:ok, status, headers, rest} <- parse_head(prefix),
         {:ok, body} <-
           spooled_body(method, status, headers, raw, byte_size(prefix) - byte_size(rest), read) do
      {:ok, %{status: status, headers: headers, body: body, exchange_id: exchange_id}}
    else
      {:error, reason} ->
        Logger.warning("[ForwardCall] unreadable response: #{inspect(reason)}")
        {:error, "connection", "the response could not be read: #{inspect(reason)}"}

      {:error, type, message} ->
        {:error, type, message}
    end
  end

  defp spooled_body("HEAD", _status, _headers, _raw, _offset, _read), do: {:ok, <<>>}

  defp spooled_body(_method, status, _headers, _raw, _offset, _read) when status in [204, 304],
    do: {:ok, <<>>}

  defp spooled_body(_method, _status, headers, raw, offset, read) do
    {:file, _path, size} = raw
    spool = BodySpool.open(Keyword.put(read.spool, :side, "call"))

    result =
      case framing(headers, size - offset) do
        :invalid -> {:error, :invalid_content_length}
        {:length, n} when n > size - offset -> {:error, :incomplete_body}
        {:length, n} -> copy_range(raw, offset, n, spool, read.cap)
        :chunked -> decode_chunked(raw, offset, spool, read.cap)
      end

    case result do
      {:ok, spool} ->
        spooled_result(spool)

      {:error, :too_large} ->
        BodySpool.discard(spool)
        {:error, "response_too_large", "the response is larger than #{read.cap} bytes"}

      {:error, cause} when cause in [:spool_failed, :disk_budget] ->
        {:error, "unavailable", not_held(cause)}

      {:error, reason} ->
        BodySpool.discard(spool)
        {:error, reason}
    end
  end

  # How the body after the head is framed; read to the close (`rest`
  # bytes) without a length.
  defp framing(headers, rest) do
    cond do
      chunked?(headers) -> :chunked
      content_length_of(headers) == :invalid -> :invalid
      length = content_length_of(headers) -> {:length, length}
      true -> {:length, rest}
    end
  end

  # Why a spool could not hold the response (`BodySpool.feed/2`).
  defp not_held(:disk_budget),
    do: "the response could not be held: the disk budget for held bodies is full"

  defp not_held(:spool_failed), do: "the response could not be held: spool failed"

  defp spooled_result(spool) do
    case BodySpool.to_body(spool) do
      {:ok, {:inline, bytes}} ->
        {:ok, bytes}

      {:ok, body} ->
        {:ok, body}

      {:error, :spool_failed} ->
        {:error, "unavailable", "the response could not be held: spool failed"}
    end
  end

  # `n` bytes of the raw file from `offset`, into `spool`.
  defp copy_range(raw, offset, n, spool, cap) do
    if n > cap do
      {:error, :too_large}
    else
      raw
      |> stream_from(offset, n)
      |> Enum.reduce_while({:ok, spool}, fn chunk, {:ok, spool} -> feed(spool, chunk) end)
    end
  end

  # The raw file from `offset` through its chunked framing, decoded into
  # `spool`; the body ends at the last chunk.
  defp decode_chunked({:file, _path, size} = raw, offset, spool, cap) do
    raw
    |> stream_from(offset, size - offset)
    |> Enum.reduce_while({:more, H1ChunkedDecoder.new(unwrap: true), spool}, fn chunk,
                                                                                {:more, dec,
                                                                                 spool} ->
      case H1ChunkedDecoder.feed(dec, chunk) do
        {:more, decoded, dec} -> decoded_chunk(spool, decoded, cap, {:more, dec})
        {:done, decoded, _leftover, _trailers} -> decoded_chunk(spool, decoded, cap, :done)
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:done, spool} -> {:ok, spool}
      {:more, _dec, _spool} -> {:error, :incomplete_chunked_body}
      {:error, _reason} = error -> error
    end
  end

  defp decoded_chunk(spool, decoded, cap, next) do
    with {:ok, spool} <- BodySpool.feed(spool, decoded),
         true <- BodySpool.size(spool) <= cap do
      case next do
        :done -> {:halt, {:done, spool}}
        {:more, dec} -> {:cont, {:more, dec, spool}}
      end
    else
      false -> {:halt, {:error, :too_large}}
      {:error, cause, _recovered} -> {:halt, {:error, cause}}
    end
  end

  defp feed(spool, chunk) do
    case BodySpool.feed(spool, chunk) do
      {:ok, spool} -> {:cont, {:ok, spool}}
      {:error, cause, _recovered} -> {:halt, {:error, cause}}
    end
  end

  defp stream_from({:file, path, _size}, offset, n) do
    Stream.resource(
      fn ->
        {:ok, fd} = :file.open(path, [:read, :raw, :binary])
        {:ok, _} = :file.position(fd, offset)
        {fd, n}
      end,
      fn
        {fd, 0} ->
          {:halt, {fd, 0}}

        {fd, left} ->
          case :file.read(fd, min(left, 65_536)) do
            {:ok, bytes} -> {[bytes], {fd, left - byte_size(bytes)}}
            _eof_or_error -> {:halt, {fd, 0}}
          end
      end,
      fn {fd, _left} -> :file.close(fd) end
    )
  end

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
  end

  # Chunked when the last transfer coding, across every field, is exactly
  # `chunked` (RFC 9112 §6.3), not when the word appears in one.
  defp chunked?(headers) do
    headers
    |> Enum.filter(fn {name, _value} -> HeaderUtils.lower?(name, "transfer-encoding") end)
    |> Enum.flat_map(fn {_name, value} -> String.split(value, ",") end)
    |> Enum.map(&(&1 |> String.trim() |> HeaderUtils.lower_value()))
    |> Enum.reject(&(&1 == ""))
    |> List.last()
    |> Kernel.==("chunked")
  end

  # Every `content-length` must agree (RFC 9110 §8.6): lengths that differ
  # are no length the body can be read by.
  defp content_length_of(headers) do
    lengths =
      for {name, value} <- headers, HeaderUtils.lower?(name, "content-length") do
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
