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
  most bytes of the response read, default 16 MiB, `:infinity` for none),
  `send_traceparent` (`true`, `false`, or `:tenant`, the default: the
  tenant's setting or an earlier Configuration step's) and
  `redact_credentials?` (the call's recording redacts its credentials).

  A step inside Throttle or Circuit breaker containers has its calls pass
  them, as a Request step's do: a call waits for a turn within its time
  (the wait comes off `timeout_ms`), its outcome counts towards the breaker,
  and a refused call fails `throttled` or `circuit_open` without being sent.
  A call whose time ran out while it waited for a turn fails `timeout`, as
  one the upstream did not answer in time does; only the message tells them
  apart, and neither was answered. A plugin that retries calls each attempt
  through `call/3`, so every attempt passes them.

  The call may carry the exchange's stamped secret references
  (`{{secret.NAME}}` in a template the step resolved) in any part of its
  request: they resolve as it leaves.

  A response body read past the tenant's spool threshold comes back as a file
  (`Plugin.Body`), which the step releases (`Plugin.Body.release/1`) once it is
  done with it; a smaller one as a binary.

  `recorded_body/2` reads the body a recorded call kept, for a plugin's
  `replay_recorded/2`.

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
  (calls nest too deep), `blocked` (the tenant's policy), or `throttled` or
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

  @type option ::
          {:as, {:proxy_user, String.t()}}
          | {:upstream, upstream()}
          | {:timeout_ms, pos_integer()}
          | {:cap, pos_integer() | :infinity}
          | {:send_traceparent, boolean() | :tenant}
          | {:redact_credentials?, boolean()}

  @doc """
  Makes the call for the step `context` belongs to. Raises `ArgumentError`
  when the options name neither or both of `:as` and `:upstream`, or an
  `:upstream` whose `:plugin` is not a plugin module. An `:upstream` call
  for another plugin than the one whose step runs is refused with
  `invalid_request`.
  """
  @spec call(map(), request(), [option()]) ::
          {:ok, response()} | {:error, error_type(), String.t()}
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
