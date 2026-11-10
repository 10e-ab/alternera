defmodule AlterneraProxy.Pipelines.OutboundCall do
  @moduledoc """
  A step's call out of the proxy, made through the forward side
  (`Proxy.ForwardCall`), so it is an exchange of its own, recorded with the
  exchange that made it as its parent and in its trace.

  Two callers share it. The Request step builds its own call (its templates,
  its secret parts, its auth profile) and takes the parts that come from the
  running exchange from `context_fields/1`. A plugin from another project
  calls `AlterneraProxy.Plugin.Provisional.Outbound.call/3`, which reaches
  `request/3` here through `Plugins.PluginHost`.

  The forward call module is `config :alternera_proxy, :forward_call`, which
  tests point at a stub.
  """

  require Logger

  alias AlterneraProxy.Plugin.CallAdapter
  alias AlterneraProxy.Proxy.CallerAssertion
  alias AlterneraProxy.Proxy.ForwardCall
  alias AlterneraProxy.Settings

  @doc """
  The parts of a call that come from the exchange the step runs in (its
  request, from `context.view` or, for a step that takes no view, the
  runner's `context.exchange_request`) and from the context: the tenant, the parent exchange,
  the trace the call joins, the secret token its stamped references resolve
  with, the auth-profile token fetch the exchange is (so a call does not wait
  on its own token), the signed-in caller the call is made for, and the
  call's depth.
  """
  @spec context_fields(map()) :: map()
  def context_fields(context) do
    request = exchange_request(context)

    %{
      tenant_id: Map.get(context, :tenant_id),
      parent_exchange_id: exchange_id(request),
      # The exchange's own id unless it is in another trace, with the flags
      # and `tracestate` that trace arrived with (`Proxy.TraceContext`).
      trace_id: trace_id(request),
      trace_flags: Map.get(request, :trace_flags),
      tracestate: Map.get(request, :tracestate),
      secret_token: request_string(request, :secret_token),
      token_fetch: token_fetch(request),
      on_behalf_of: CallerAssertion.on_behalf_of(Map.get(request, :auth_info)),
      depth: Map.get(context, :call_depth, 0) + 1
    }
  end

  @doc """
  Whether a call carries its trace on the wire: `true` or `false` as the step
  chose, or for `:tenant` an earlier Configuration step's choice, else the
  tenant's (read at the call, from the settings cache).
  """
  @spec send_traceparent?(boolean() | :tenant, map()) :: boolean()
  def send_traceparent?(choice, _context) when is_boolean(choice), do: choice

  def send_traceparent?(:tenant, context) do
    case context do
      %{directives: %{pipeline_calls_send_traceparent: value}} -> value
      _ -> Settings.get_pipeline_calls_send_traceparent(Map.get(context, :tenant_id))
    end
  end

  @doc """
  A plugin's call (`Plugin.Provisional.Outbound.call/3`): `request` (method,
  url, headers, body) with the exchange's parts, made as `opts[:as]`
  (`{:proxy_user, id}`) or `opts[:upstream]` (a name the plugin claims,
  `ForwardCall.upstream()`), within `opts[:timeout_ms]`, else the step's time
  left. The call may carry the exchange's stamped secret references anywhere
  in its request: nothing says where a plugin put them.

  An `upstream` call goes out only for the plugin whose step is running
  (`context.plugin`, which the runner sets): a plugin cannot name another
  plugin's upstream.

  The call passes the guards of the Throttle and Circuit breaker containers
  around the step (`context.guards`) as a Request step's attempt does: it
  waits for a turn within its time, and a refused call fails `throttled` or
  `circuit_open` without being sent. The Request step keeps its own loop
  (`Plugins.Request`), since it retries and follows redirects per attempt.
  """
  @spec request(map(), map(), keyword()) ::
          {:ok, ForwardCall.response()} | {:error, String.t(), String.t()}
  def request(request, context, opts) do
    call =
      context
      |> context_fields()
      |> Map.merge(%{
        method: request.method,
        url: request.url,
        headers: Map.get(request, :headers, []),
        body: Map.get(request, :body),
        timeout_ms: Keyword.get(opts, :timeout_ms) || Map.get(context, :time_left_ms, 10_000),
        send_traceparent?:
          send_traceparent?(Keyword.get(opts, :send_traceparent, :tenant), context),
        redact_credentials: Keyword.get(opts, :redact_credentials?, false)
      })

    with {:ok, call} <- as(call, opts, context) do
      guarded(
        call,
        Map.get(context, :guards, []),
        context,
        Keyword.get(opts, :cap, ForwardCall.max_response_bytes())
      )
    end
  end

  # The call past the guards of the Throttle and Circuit breaker containers
  # around the step (`context.guards`, `Pipelines.Guards`), as a Request
  # step's attempt is: a refused call is not sent, the time spent waiting for
  # a turn comes off the call's own, and what came back is reported to them.
  defp guarded(call, guards, context, cap) do
    started = System.monotonic_time(:millisecond)
    guard_context = %{tenant_id: Map.get(context, :tenant_id), time_left_ms: call.timeout_ms}

    case CallAdapter.enter_all(guards, guard_context) do
      {:ok, passes} ->
        left = call.timeout_ms - (System.monotonic_time(:millisecond) - started)

        if left > 0 do
          result = sent(%{call | timeout_ms: left}, cap, passes)
          CallAdapter.leave_all(passes, guard_outcome(result), %{})
          result
        else
          CallAdapter.leave_all(passes, :not_sent, %{})
          Logger.warning("[OutboundCall] a plugin's call ran out of time waiting for its turn")
          {:error, "timeout", "the call's time ran out waiting for its turn"}
        end

      {:error, type, message, _refusal} ->
        Logger.warning("[OutboundCall] a plugin's call was refused #{type}: #{message}")
        {:error, type, message}
    end
  end

  # The forward call, giving the passes back if it raises or exits: the
  # runner contains a step's crash without ending the process, so a throttle
  # would otherwise keep the turn until the exchange's process goes. Counted
  # as not sent, so a crash on our side never trips a breaker.
  defp sent(call, cap, passes) do
    case forward_call().request(call, cap: cap) do
      # A plugin gets the type and message; the exchange a failed call
      # was recorded under is the Request step's (`ForwardCall.request/2`).
      {:error, type, message, _call} -> {:error, type, message}
      result -> result
    end
  catch
    kind, reason ->
      CallAdapter.leave_all(passes, :not_sent, %{})
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp guard_outcome({:ok, response}), do: {:response, response.status, response.headers}
  defp guard_outcome({:error, type, _message}), do: {:error, type}

  @doc "The forward call module: `ForwardCall`, or the stub a test configured."
  @spec forward_call() :: module()
  def forward_call, do: Application.get_env(:alternera_proxy, :forward_call, ForwardCall)

  defp as(call, opts, context) do
    case {Keyword.get(opts, :as), Keyword.get(opts, :upstream)} do
      {{:proxy_user, id}, nil} ->
        {:ok, Map.put(call, :proxy_user_id, id)}

      {nil, %{plugin: id} = upstream} ->
        if caller_id(context) == id do
          {:ok, Map.put(call, :upstream, upstream)}
        else
          Logger.warning(
            "[OutboundCall] refused a call to #{inspect(id)}'s upstream from the step of " <>
              inspect(Map.get(context, :plugin))
          )

          {:error, "invalid_request", "a plugin's call goes only to its own upstream"}
        end

      # `Plugin.Provisional.Outbound` refuses these before the host is
      # asked; a caller that skipped it gets a refusal, not a crash.
      _other ->
        Logger.warning(
          "[OutboundCall] refused a call naming neither or both of as: and upstream:"
        )

        {:error, "invalid_request",
         "a call is made as: {:proxy_user, id} or for a plugin's upstream:, one of them"}
    end
  end

  # The id of the plugin whose step makes the call, or nil outside a run.
  defp caller_id(%{plugin: module}) when is_atom(module) and not is_nil(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :__plugin__, 0),
      do: module.__plugin__().id
  end

  defp caller_id(_context), do: nil

  # The view's request, as the step's writes so far left it, else the
  # runner's reference to the exchange's.
  defp exchange_request(context) do
    case context do
      %{view: %{request: %{} = request}} -> request
      %{exchange_request: %{} = request} -> request
      _ -> %{}
    end
  end

  defp exchange_id(request), do: request_string(request, :id)

  # The trace the exchange is in, else its own id; nil for a request with
  # neither (a step played in the editor).
  defp trace_id(request), do: request_string(request, :trace_id) || exchange_id(request)

  # The token an exchange that is an auth profile's token fetch is fetching
  # (`auth_info.token_fetch`, `Proxy.InternalAuth`), or nil.
  defp token_fetch(request) do
    case Map.get(request, :auth_info) do
      %{token_fetch: %{profile_id: _} = fetch} -> fetch
      _ -> nil
    end
  end

  defp request_string(request, key) do
    case Map.get(request, key) do
      value when is_binary(value) -> value
      _ -> nil
    end
  end
end
