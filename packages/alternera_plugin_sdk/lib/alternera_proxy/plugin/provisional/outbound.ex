defmodule AlterneraProxy.Plugin.Provisional.Outbound do
  @moduledoc """
  Provisional: added for plugins that run processes of their own, and a
  change to it needs a changelog line but no new major
  (`docs/USER_PLUGINS_DESIGN.md`). The namespace has nothing to do with the
  context's `:provisional?` key.

  A step's HTTP call out of the proxy, made the way a Request step makes its
  own: through the forward side, so it is an exchange of its own, recorded
  with the exchange the step runs for as its parent and in its trace, and
  everything the forward side does to a client's request happens to it
  (forward pipelines, the SSRF guard, the tenant's outbound protocols, the
  connection pools, the recording).

  A call is made as one of two things:

    * `as: {:proxy_user, id}`, a proxy user of the tenant granted to
      pipelines: the forward side's pipelines, mocks and spies for that user
      apply, as to a Request step's call;
    * `upstream: %{plugin: MyPlugin, protocol: :http1 | :http2, headers: [...]}`,
      the plugin's own processes under a host suffix it claims
      (`Plugin.Provisional.Upstream`): the URL's host must be one of its names.
      The call is dialed where the plugin says, speaks `protocol` whatever the
      tenant's settings say, and carries `headers` (a token, say) written as
      the request leaves, never seen by a pipeline step or kept by the
      recording; a header of the same name a pipeline step set does not
      leave beside it, and a framing or connection field (`host`,
      `content-length`, `transfer-encoding`, `connection`, `keep-alive`, `te`,
      `upgrade`) is refused. `MyPlugin` is the plugin whose step makes the
      call: another plugin's names are refused. It acts as no proxy user.

  Other options: `timeout_ms` (default: the step's time left), `cap` (the
  most bytes of the response read, default `max_response_bytes/0`,
  `:infinity` for none; a larger response fails `response_too_large`), `send_traceparent` (`true`, `false`, or `:tenant`,
  the default: the tenant's setting or an earlier Configuration step's),
  `redact_credentials?` (the call's recording redacts its credentials) and
  `references` (`%{url: text, header_values: [text], source: location |
  nil}`: the step's templates the call was built from, so the call's
  exchange starts out knowing which of its parts may hold the exchange's
  stamped secret references; without it, any part may).

  A step inside Throttle or Circuit breaker containers has its calls pass
  them, as a Request step's do: a call waits for a turn within its time
  (the wait comes off `timeout_ms`), its outcome counts towards the breaker,
  and a refused call fails `throttled` or `circuit_open` without being sent.
  A call whose time ran out while it waited for a turn fails `timeout`, as
  one the upstream did not answer in time does; only the message tells them
  apart, and neither was answered. A plugin that retries calls each attempt
  through `call/3`, so every attempt passes them.

  A failure that says more is `{:error, type, message, details}`, with any
  of: `exchange_id`, the exchange the failed call was recorded under (it
  reached the forward side); `sent: false`, the call never left (a
  container refused it, or its time ran out waiting for a turn), with the
  refusal's `status` and `retry_after_ms` when a container refused it; and
  `waited_us`, the time it waited for a turn. A response carries
  `waited_us` too.

  The call may carry the exchange's stamped secret references
  (`{{secret.NAME}}` in a template the step resolved) in any part of its
  request: they resolve as it leaves.

  A response body read past the tenant's spool threshold comes back as a file
  (`Plugin.Body`), which the step releases (`Plugin.Body.release/1`) once it is
  done with it; a smaller one as a binary.

  `recorded_body/2` reads the body a recorded call kept, for a plugin's
  `replay_recorded/2`. `unstamp/1` gives text as the recording shows it, a
  stamped secret reference as the setting wrote it. `framing_headers/0`
  names the headers the proxy frames a call with, which a step may not set,
  `max_response_bytes/0` the default cap, and `retry_after_ms/2` reads the
  pause a `429` or `503` asks for.

  In a plugin's own tests (`Plugin.Test.Host`) nothing leaves the process:
  `Plugin.Test.stub_outbound/1` answers the calls.
  """

  alias AlterneraProxy.Plugin.Body
  alias AlterneraProxy.Plugin.Host

  @typedoc "What to send. `headers` are `{name, value}`; `body` a binary or a held body."
  @type request :: %{
          required(:method) => String.t(),
          required(:url) => String.t(),
          optional(:headers) => [{String.t(), String.t()}],
          optional(:body) => binary() | Body.t() | nil
        }

  @typedoc "What came back. `exchange_id` is the call's own recorded exchange."
  @type response :: %{
          required(:status) => 100..599,
          required(:headers) => [{String.t(), String.t()}],
          required(:body) => binary() | Body.t(),
          required(:exchange_id) => String.t(),
          optional(atom()) => term()
        }

  @typedoc """
  Why a call failed: `connection`, `timeout`, `tls`, `unavailable` (nothing
  was sent), `not_found` (the proxy user is not granted), `invalid_request`
  (the call itself is refused: a method, a header, a URL), `depth_exceeded`
  (calls nest too deep), `blocked` (the tenant's policy),
  `response_too_large` (the response was larger than the call's `cap`), or `throttled` or
  `circuit_open` (a Throttle or Circuit breaker container around the step
  refused the call, which was not sent).
  """
  @type error_type :: String.t()

  @typedoc "A plugin's own processes as the call's target (see the moduledoc)."
  @type upstream :: %{
          required(:plugin) => module(),
          required(:protocol) => :http1 | :http2,
          optional(:headers) => [{String.t(), String.t()}]
        }

  @typedoc "The step's templates a call was built from (see the moduledoc)."
  @type references :: %{
          required(:url) => String.t() | nil,
          required(:header_values) => [String.t()],
          required(:source) => map() | nil
        }

  @typedoc "What a failure may say besides its type and message (see the moduledoc)."
  @type details :: %{
          optional(:exchange_id) => String.t() | nil,
          optional(:sent) => false,
          optional(:status) => 100..599,
          optional(:retry_after_ms) => non_neg_integer() | nil,
          optional(:waited_us) => non_neg_integer()
        }

  @type option ::
          {:as, {:proxy_user, String.t()}}
          | {:upstream, upstream()}
          | {:timeout_ms, pos_integer()}
          | {:cap, pos_integer() | :infinity}
          | {:send_traceparent, boolean() | :tenant}
          | {:redact_credentials?, boolean()}
          | {:references, references()}

  # The headers the proxy frames a call with; a step's headers never set them.
  @framing_headers ~w(host content-length transfer-encoding connection proxy-connection
                      proxy-authorization te upgrade alternera-proxy-depth)

  # A response read into a step is held whole; this bounds it unless the
  # caller passes its own `:cap`.
  @max_response_bytes 16 * 1024 * 1024

  @doc """
  Makes the call for the step `context` belongs to. Raises `ArgumentError`
  when the options name neither or both of `:as` and `:upstream`, or an
  `:upstream` whose `:plugin` is not a plugin module. An `:upstream` call
  for another plugin than the one whose step runs is refused with
  `invalid_request`.
  """
  @spec call(map(), request(), [option()]) ::
          {:ok, response()}
          | {:error, error_type(), String.t()}
          | {:error, error_type(), String.t(), details()}
  def call(context, %{method: method, url: url} = request, opts \\ [])
      when is_map(context) and is_binary(method) and is_binary(url) do
    Host.impl().outbound_call(request, context, check_opts!(opts))
  end

  @doc """
  The `side` body a recorded exchange kept (an exchange as `replay_recorded/2`
  gets it): `{:ok, body}`, an empty body when it had none, or `{:error,
  message}`, a sentence fragment saying why it cannot be read ("is not
  stored", "was recorded only in part").
  """
  @spec recorded_body(map(), :request | :response) :: {:ok, binary()} | {:error, String.t()}
  def recorded_body(exchange, side) when is_map(exchange) and side in [:request, :response] do
    case Host.impl().recorded_body(exchange, side) do
      {:ok, body} -> {:ok, body}
      {:error, :none} -> {:ok, <<>>}
      {:error, message} when is_binary(message) -> {:error, message}
    end
  end

  @doc "The headers the proxy frames a call with (lower case), which a step may not set."
  @spec framing_headers() :: [String.t()]
  def framing_headers, do: @framing_headers

  @doc """
  The most bytes one header field line of a call's request may hold, name,
  colon and value: the proxy's own limit on a head it reads, which a forward
  pipeline on the call reads the head under. A step that builds a header from
  data (a JSON document, a list of values) checks against it before it sends,
  and refuses the step itself, rather than have the call fail on the way out.
  """
  @spec max_header_bytes() :: pos_integer()
  def max_header_bytes, do: Host.impl().max_header_size_bytes()

  @doc "The most bytes of a response body a call reads unless it passes its own `:cap`."
  @spec max_response_bytes() :: pos_integer()
  def max_response_bytes, do: @max_response_bytes

  @doc """
  `text` as the recording shows it: a secret reference stamped with the
  exchange's token (`{{secret.NAME.TOKEN}}`, raw or percent-encoded) as the
  setting wrote it, `{{secret.NAME}}`. Text without one comes back as it is.
  """
  @spec unstamp(String.t()) :: String.t()
  def unstamp(text) when is_binary(text), do: Host.impl().unstamp(text)

  @doc """
  The pause, in ms, that a `429` or `503` response asks for in its
  `Retry-After` (seconds or an HTTP date); nil for any other status, or
  without a header that parses.
  """
  @spec retry_after_ms(100..599, [{String.t(), String.t()}]) :: non_neg_integer() | nil
  def retry_after_ms(status, headers) when status in [429, 503] and is_list(headers),
    do: retry_after_ms(headers)

  def retry_after_ms(_status, _headers), do: nil

  @doc """
  The pause, in ms, that `headers`' `Retry-After` asks for (seconds or an
  HTTP date), whatever the status; nil without one that parses.
  """
  @spec retry_after_ms([{String.t(), String.t()}]) :: non_neg_integer() | nil
  def retry_after_ms(headers) when is_list(headers) do
    Enum.find_value(headers, fn {name, value} ->
      if String.downcase(name) == "retry-after", do: parse_retry_after(String.trim(value))
    end)
  end

  defp parse_retry_after(value) do
    case Integer.parse(value) do
      {seconds, ""} when seconds >= 0 ->
        seconds * 1000

      _other ->
        with {:ok, at} <- http_date(value) do
          max(DateTime.diff(at, DateTime.utc_now(), :millisecond), 0)
        end
    end
  end

  # An HTTP date in any of the three forms RFC 9110 lets a recipient read.
  defp http_date(value) do
    case :httpd_util.convert_request_date(String.to_charlist(value)) do
      {{_y, _m, _d}, {_h, _min, _s}} = erl ->
        {:ok, erl |> NaiveDateTime.from_erl!() |> DateTime.from_naive!("Etc/UTC")}

      _bad ->
        nil
    end
  rescue
    _error -> nil
  end

  defp check_opts!(opts) do
    case {Keyword.get(opts, :as), Keyword.get(opts, :upstream)} do
      {{:proxy_user, id}, nil} when is_binary(id) ->
        opts

      {nil, %{plugin: plugin, protocol: protocol} = upstream}
      when is_atom(plugin) and protocol in [:http1, :http2] ->
        Keyword.put(opts, :upstream, %{
          plugin: plugin_id!(plugin),
          protocol: protocol,
          headers: Map.get(upstream, :headers, [])
        })

      _other ->
        raise ArgumentError,
              "an outbound call takes one of as: {:proxy_user, id} and upstream: " <>
                "%{plugin: module, protocol: :http1 | :http2}"
    end
  end

  defp plugin_id!(plugin) do
    if Code.ensure_loaded?(plugin) and function_exported?(plugin, :__plugin__, 0) do
      plugin.__plugin__().id
    else
      raise ArgumentError,
            "upstream: %{plugin: #{inspect(plugin)}} names a module that is not a plugin " <>
              "(`use AlterneraProxy.Plugin`)"
    end
  end
end
