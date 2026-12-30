defmodule Alternera.Pipelines.OutboundCall do
  @moduledoc """
  A step's call out of the proxy, made through the forward side
  (`Proxy.ForwardCall`), so it is an exchange of its own, recorded with the
  exchange that made it as its parent and in its trace.

  Every plugin, the Request step among them, calls
  `Alternera.Plugin.Provisional.Outbound.call/3`, which reaches
  `request/3` here through `Plugins.PluginHost`; the parts that come from the
  running exchange are `context_fields/1`.

  The forward call module is `config :alternera, :forward_call`, which
  tests point at a stub, for their own process tree only through
  `Alternera.ScopedEnv.put_test_override/2`.
  """

  require Logger

  alias Alternera.Pipelines.SecretParts
  alias Alternera.Pipelines.TenantVars
  alias Alternera.Plugin.CallAdapter
  alias Alternera.Proxy.ClientIdentityToken
  alias Alternera.Proxy.DraftCall
  alias Alternera.Proxy.ForwardCall
  alias Alternera.Proxy.Simulated
  alias Alternera.Settings

  defp outside_trace?(auth_info),
    do: Simulated.of(auth_info) != nil and not Simulated.own?(auth_info)

  @doc """
  The parts of a call that come from the exchange the step runs in (its
  request, from `context.view` or, for a step that takes no view, the
  runner's `context.exchange_request`) and from the context: the tenant, the parent exchange,
  the trace the call joins, the secret token its stamped references resolve
  with, the auth-profile token fetch the exchange is (so a call does not wait
  on its own token), the signed-in client the call is made for, the
  client connection's key exchange, and the call's depth, and the environment the exchange runs in, which its calls
  run in too.
  """
  @spec context_fields(map()) :: map()
  def context_fields(context) do
    request = exchange_request(context)

    %{
      tenant_id: Map.get(context, :tenant_id),
      parent_exchange_id: exchange_id(request),
      # The pipeline whose step makes the call: an alert rule on the calls
      # a pipeline made counts it (`CallCounts.made_by?/2`).
      made_by: Map.get(context, :pipeline_id),
      # The exchange's own id unless it is in another trace, with the flags
      # and `tracestate` that trace arrived with (`Proxy.TraceContext`).
      trace_id: Map.get(context, :trace_id) || trace_id(request),
      trace_flags: Map.get(request, :trace_flags),
      tracestate: Map.get(request, :tracestate),
      # A call made for a request from outside that names a simulation's
      # trace is no more the run's own than that request (`Proxy.Simulated`).
      outside_trace: outside_trace?(Map.get(request, :auth_info)),
      secret_token: request_string(request, :secret_token),
      token_fetch: token_fetch(request),
      on_behalf_of: ClientIdentityToken.on_behalf_of(Map.get(request, :auth_info)),
      # The exchange's client connection's key exchange: the call's own
      # socket is the proxy's loopback, so a `key_exchange` condition on its
      # client reads this instead (nil, unknown, with no exchange).
      client_key_exchange: request_string(request, :key_exchange),
      # The call runs in the exchange's environment, whichever client it
      # is made as (`Proxy.RequestEnvironment.put/2`); a message source's
      # context, which has no exchange, names its trigger's own.
      environment_id: TenantVars.environment(request) || Map.get(context, :environment_id),
      request_draft: request_draft(request),
      open_draft: open_draft(request),
      draft_call: DraftCall.of(Map.get(request, :auth_info)),
      without_pipeline: without_pipeline(request),
      depth: Map.get(context, :call_depth, 0) + 1
    }
    |> with_record_exchange(request, context)
  end

  @doc """
  Whether the exchange a step runs in runs a draft (`DraftCall.runs_draft?/1`),
  in every pipeline of it: the draft, a saved one it calls and one around it.
  """
  @spec draft_run?(map()) :: boolean()
  def draft_run?(context),
    do: context |> exchange_request() |> Map.get(:auth_info) |> DraftCall.runs_draft?()

  defp request_draft(%{auth_info: %{request_draft: id}}) when is_binary(id), do: id
  defp request_draft(_request), do: nil

  # A pipeline's unsaved draft a send runs (`Proxy.ForwardCall`): the calls its
  # steps make run it too.
  defp open_draft(%{auth_info: %{open_draft: %{id: _} = pipeline}}), do: pipeline
  defp open_draft(_request), do: nil

  # A request served without one pipeline (`Testing.OldPlatform`): so are the
  # calls other pipelines make for it.
  defp without_pipeline(%{auth_info: %{without_pipeline: %{id: _, name: _} = pipeline}}),
    do: pipeline

  defp without_pipeline(_request), do: nil

  # An exchange that is not recorded (a trigger's run with recording off)
  # makes calls that are not recorded either (`Proxy.ForwardCall`), and a
  # context that says so itself (a message source's, `Triggers.Source`,
  # which has no exchange) makes none that are, or, with
  # `{:unless_empty_receive, source}`, none that are a receive the source
  # says brought nothing (`Proxy.Streaming.Recording`).
  defp with_record_exchange(fields, request, context) do
    cond do
      Map.get(context, :record_exchange) == false ->
        Map.put(fields, :record_exchange, false)

      match?({:unless_empty_receive, _source}, Map.get(context, :record_exchange)) ->
        Map.put(fields, :record_exchange, context.record_exchange)

      match?(%{record_exchange: false}, Map.get(request, :auth_info)) ->
        Map.put(fields, :record_exchange, false)

      true ->
        fields
    end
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
  (`{:client, id}`) or `opts[:upstream]` (a name the plugin claims,
  `ForwardCall.upstream()`), within `opts[:timeout_ms]`, else the step's time
  left. The call may carry the exchange's stamped secret references anywhere
  in its request: nothing says where a plugin put them.

  An `upstream` call goes out only for the plugin whose step is running
  (`context.plugin`, which the runner sets): a plugin cannot name another
  plugin's upstream.

  The call passes the guards of the Throttle and Circuit breaker containers
  around the step (`context.guards`): it waits for a turn within its time,
  and a refused call fails `throttled` or `circuit_open` without being sent
  (`sent: false`, with the refusal's `status` and `retry_after_ms`). A step
  that retries or follows redirects (`Plugins.Request`) calls once per
  attempt, so every attempt passes them. With `references` the call's
  exchange is told which of its parts may hold the exchange's stamped
  secret references (`SecretParts.of_call/4`).
  """
  @spec request(map(), map(), keyword()) ::
          {:ok, ForwardCall.response()}
          | {:error, String.t(), String.t()}
          | {:error, String.t(), String.t(), map()}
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
      |> with_secrets(Keyword.get(opts, :references), context)

    with {:ok, call} <- as(call, opts, context) do
      guarded(
        call,
        Map.get(context, :guards, []),
        context,
        Keyword.get(opts, :cap, ForwardCall.max_response_bytes())
      )
    end
  end

  # The parts the call carries the exchange's stamped references in, from
  # the templates the step built it from (`SecretParts.of_call/4`) and the
  # parts of the exchange that hold one; a call that names none may carry
  # them anywhere (`ForwardCall`'s `:unknown`).
  defp with_secrets(call, %{url: url, header_values: values, source: source}, context),
    do: Map.put(call, :secrets, SecretParts.of_call(url, values, source, secrets(context)))

  defp with_secrets(call, _none, _context), do: call

  defp secrets(context) do
    case Map.get(context, :secrets) do
      parts when is_list(parts) -> parts
      _none -> []
    end
  end

  # The call past the guards of the Throttle and Circuit breaker containers
  # around the step (`context.guards`, `Pipelines.Guards`), as a Request
  # step's attempt is: a refused call is not sent, the time spent waiting for
  # a turn comes off the call's own, and what came back is reported to them.
  # The time waited goes with what came back (`waited_us`), and a call that
  # never left says so (`sent: false`), with the refusal's status and pause.
  defp guarded(call, guards, context, cap) do
    started = System.monotonic_time(:microsecond)
    # A gate keeps its state per environment, a draft's in a space of its own.
    environment_id = Map.get(context, :environment_id)

    guard_context = %{
      tenant_id: Map.get(context, :tenant_id),
      environment_id: environment_id,
      gate_environment_id: Map.get(context, :gate_environment_id, environment_id),
      time_left_ms: call.timeout_ms
    }

    case CallAdapter.enter_all(guards, guard_context) do
      {:ok, passes} ->
        waited_us = System.monotonic_time(:microsecond) - started
        left = call.timeout_ms - div(waited_us, 1000)

        if left > 0 do
          result = sent(%{call | timeout_ms: left}, cap, passes)
          CallAdapter.leave_all(passes, guard_outcome(result), %{})
          waited(result, waited_us)
        else
          CallAdapter.leave_all(passes, :not_sent, %{})
          Logger.warning("[OutboundCall] a plugin's call ran out of time waiting for its turn")

          {:error, "timeout", "the call's time ran out waiting for its turn",
           %{sent: false, waited_us: waited_us}}
        end

      {:error, type, message, refusal} ->
        Logger.warning("[OutboundCall] a plugin's call was refused #{type}: #{message}")
        {:error, type, message, Map.put(refusal, :sent, false)}
    end
  end

  defp waited({:ok, response}, waited_us), do: {:ok, Map.put(response, :waited_us, waited_us)}

  defp waited({:error, type, message, details}, waited_us),
    do: {:error, type, message, Map.put(details, :waited_us, waited_us)}

  defp waited({:error, type, message}, waited_us),
    do: {:error, type, message, %{waited_us: waited_us}}

  # The forward call, giving the passes back if it raises or exits: the
  # runner contains a step's crash without ending the process, so a throttle
  # would otherwise keep the turn until the exchange's process goes. Counted
  # as not sent, so a crash on our side never trips a breaker.
  defp sent(call, cap, passes) do
    case forward_call().request(call, cap: cap) do
      # The exchange a failed call was recorded under, when it reached the
      # forward side (`ForwardCall.request/2`).
      {:error, type, message, %{} = recorded} ->
        {:error, type, message, Map.take(recorded, [:exchange_id])}

      result ->
        result
    end
  catch
    kind, reason ->
      CallAdapter.leave_all(passes, :not_sent, %{})
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp guard_outcome({:ok, response}), do: {:response, response.status, response.headers}
  defp guard_outcome({:error, type, _message}), do: {:error, type}
  defp guard_outcome({:error, type, _message, _details}), do: {:error, type}

  @doc "The forward call module: `ForwardCall`, or the stub a test configured."
  @spec forward_call() :: module()
  def forward_call, do: Alternera.ScopedEnv.get(:forward_call, ForwardCall)

  defp as(call, opts, context) do
    case {Keyword.get(opts, :as), Keyword.get(opts, :upstream)} do
      {{:client, id}, nil} ->
        {:ok, Map.put(call, :as_client_id, id)}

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
         "a call is made as: {:client, id} or for a plugin's upstream:, one of them"}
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
