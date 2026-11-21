defmodule AlterneraProxy.Plugins.Camel.Source do
  @moduledoc """
  A Camel consumer route as a message source
  (`AlterneraProxy.Plugin.Provisional.Source`), which a source trigger
  reads: a route on one of the tenant's Camel hosts that ends at
  `alternera:source:<name>` parks each delivery its consumer gets, and the
  trigger's runner pulls them, runs a pipeline once per message and settles
  each by how its run ended. The host's side is `Sources` in its runtime
  (`host_runtime`); RabbitMQ (`spring-rabbitmq`) is the component it
  supports today.

  Its settings: `host`, the Camel host (an entry of the tenant's whose
  `protocol` serves HTTP, `:http1`, `:http2`, `:https1` or `:https2`), and
  `source`, the name its route ends at. How long a poll waits, how long a
  message is held and how many come at once are the runner's.

  The calls go over the host's HTTP channel (`PluginHosts.Endpoint`), each
  through `Plugin.Provisional.Outbound` with the host as its upstream, as a
  Camel step's calls do, so the trigger's `record_source_calls` records
  them; they are the plugin's calls, made as no proxy user:

    * open: `POST /sources/<name>/open` with the trigger's `prefetch`, the
      messages it may hold at once (`max_messages` of the context), which a
      route's `prefetchCount={{alternera:source:prefetch}}` takes. The
      host checks the route, starts it and answers a session. The source
      keeps the member it opened on (its process, port and token) for the
      session: the deliveries are parked in that member's memory, so every
      later call goes to it. A member that restarted has another port and
      token: its calls fail, a receive's as `session_lost` (the runner opens
      the source again), a settle's as `gone` for each handle (the broker
      has delivered it again);
    * receive: `POST /sources/<name>/receive`, a long poll of up to the
      runner's wait;
    * settle and extend: `POST /sources/<name>/settle` and `…/extend`,
      every handle answered on its own;
    * close: `POST /sources/<name>/close`: the host gives back what it
      holds and stops the route.

  A `{:retry, delay}` is kept by the host for the delay, then requeued: the
  broker (RabbitMQ) redelivers a requeued message at once, so a member that
  dies during the delay has it delivered again sooner.
  """

  @behaviour AlterneraProxy.Plugin.Provisional.Source

  alias AlterneraProxy.Plugin.Body
  alias AlterneraProxy.Plugin.Provisional.Outbound
  alias AlterneraProxy.Plugin.Provisional.Source, as: Contract
  alias AlterneraProxy.PluginHosts
  alias AlterneraProxy.PluginHosts.{Endpoint, Host, Pool}
  alias AlterneraProxy.Plugins.Camel

  require Logger

  @http_protocols [:http1, :http2, :https1, :https2]
  # The most messages a receive brings, and its longest wait.
  @max_batch 100
  @max_wait_ms 20_000
  # RabbitMQ closes a channel holding a delivery unsettled for 30 minutes
  # (its consumer_timeout): kept under it.
  @max_hold_ms 25 * 60_000
  # What a call may take beyond its wait, and a call that waits for nothing.
  @call_margin_ms 5_000
  @call_timeout_ms 15_000
  # How long an open waits for a member, which may have to start.
  @checkout_ms 30_000
  # A source name, as the host's endpoint takes it.
  @name ~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z/

  @impl true
  def source_schema do
    [
      %{
        key: "host",
        label: "Host",
        type: :string,
        required: true,
        description:
          "The Camel host whose route feeds the source: one of the tenant's, whose protocol serves HTTP."
      },
      %{
        key: "source",
        label: "Source",
        type: :string,
        required: true,
        description:
          "The source's name: its route ends at `alternera:source:<name>` and consumes with the settings its component needs (RabbitMQ: `acknowledgeMode=MANUAL&asyncConsumer=true&prefetchCount={{alternera:source:prefetch}}`)."
      }
    ]
  end

  @impl true
  def source_init(settings) when is_map(settings) do
    checks = [host(Map.get(settings, "host")), name(Map.get(settings, "source"))]

    case for({:error, message} <- checks, do: message) do
      [] ->
        [{:ok, host}, {:ok, source}] = checks
        {:ok, %{host: host, source: source}}

      messages ->
        {:error, messages}
    end
  end

  defp host(host) when is_binary(host) do
    host = String.trim(host)

    cond do
      host == "" -> {:error, "host is required: the Camel host whose route feeds the source"}
      PluginHosts.name?(host) -> {:ok, host}
      true -> {:error, "host #{inspect(host)} is not a host's name"}
    end
  end

  defp host(_host), do: {:error, "host is required: the Camel host whose route feeds the source"}

  defp name(name) when is_binary(name) do
    name = String.trim(name)

    cond do
      name == "" ->
        {:error, "source is required: the name its route ends at, alternera:source:<name>"}

      Regex.match?(@name, name) ->
        {:ok, name}

      true ->
        {:error, "source #{inspect(name)} is not a source's name: letters, digits, . _ and -"}
    end
  end

  defp name(_name),
    do: {:error, "source is required: the name its route ends at, alternera:source:<name>"}

  @impl true
  def capabilities(_opts),
    do: %{
      max_batch: @max_batch,
      max_wait_ms: @max_wait_ms,
      max_hold_ms: @max_hold_ms,
      extend_hold: true
    }

  @impl true
  def open(%{host: host, source: source}, context) do
    tenant_id = context.tenant_id

    with :ok <- serves_http(host, tenant_id),
         {:ok, member} <- checkout(host, tenant_id) do
      session = %{
        host: host,
        source: source,
        tenant_id: tenant_id,
        member: member,
        context: context
      }

      prefetch = Map.get(context, :max_messages) || 1

      # The trigger owns the source while it is open: another trigger's
      # open is refused source_busy.
      open = %{"prefetch" => prefetch, "owner" => Map.get(context, :trigger_id)}

      case call(session, "open", open, @call_timeout_ms) do
        {:ok, %{"session" => id} = opened} when is_binary(id) ->
          Logger.info(
            "Camel source #{source} on host #{host}: opened, route #{inspect(opened["route"])}, " <>
              "prefetch #{inspect(opened["prefetch"])}"
          )

          {:ok, Map.put(session, :id, id)}

        {:ok, other} ->
          Logger.error(
            "Camel source #{source} on host #{host}: the open answered no session: #{inspect(other)}"
          )

          {:error, "invalid_response", "host #{host} answered the open with no session"}

        {:error, _type, _message} = error ->
          error
      end
    end
  end

  defp serves_http(host, tenant_id) do
    case PluginHosts.protocol(Camel, host, tenant_id) do
      nil ->
        {:error, "invalid_config", "the tenant has no Camel host #{host}"}

      protocol when protocol in @http_protocols ->
        if PluginHosts.here?(Camel, host, tenant_id),
          do: :ok,
          else: {:error, "unavailable", "Camel host #{host} does not run on this node"}

      protocol ->
        {:error, "invalid_config",
         "Camel host #{host} serves #{protocol}: a source needs a host whose protocol serves HTTP " <>
           "(http1, http2, https1 or https2)"}
    end
  end

  # One member for the session: its deliveries live in its memory.
  defp checkout(host, tenant_id) do
    case Pool.checkout(PluginHosts.key(tenant_id, host),
           registry: PluginHosts.pool_registry(Camel),
           deadline_ms: @checkout_ms
         ) do
      {:ok, member} ->
        Pool.checkin(member)

        {:ok,
         %{
           pid: member.pid,
           port: member.port,
           token: member.token,
           protocol: PluginHosts.protocol(Camel, host, tenant_id)
         }}

      {:error, :no_ready_host} ->
        {:error, "unavailable", "Camel host #{host} has no ready member serving HTTP"}
    end
  end

  @impl true
  def receive(session, max, wait_ms, hold_ms) do
    wait_ms = min(wait_ms, @max_wait_ms)

    body = %{
      "session" => session.id,
      "max" => min(max, @max_batch),
      "wait_ms" => wait_ms,
      "hold_ms" => hold_ms
    }

    case call(session, "receive", body, wait_ms + @call_margin_ms) do
      {:ok, %{"messages" => messages}} when is_list(messages) ->
        messages(messages, session)

      {:ok, other} ->
        Logger.error(
          "Camel source #{session.source}: a receive answered no messages: #{inspect(other, limit: 5)}"
        )

        {:error, "invalid_response", "host #{session.host} answered a receive with no messages"}

      {:error, _type, _message} = error ->
        error
    end
  end

  defp messages(raw, session) do
    Enum.reduce_while(raw, {:ok, []}, fn entry, {:ok, acc} ->
      case message(entry) do
        {:ok, message} ->
          {:cont, {:ok, [message | acc]}}

        :error ->
          Logger.error(
            "Camel source #{session.source}: a received message is malformed: " <>
              inspect(without_body(entry), limit: 10)
          )

          {:halt,
           {:error, "invalid_response", "host #{session.host} answered a malformed message"}}
      end
    end)
    |> case do
      {:ok, messages} -> {:ok, Enum.reverse(messages)}
      error -> error
    end
  end

  defp message(%{"id" => id, "handle" => handle} = entry)
       when is_binary(id) and is_binary(handle) do
    case body(entry) do
      {:ok, bytes} ->
        {:ok,
         %{
           id: id,
           handle: handle,
           body: bytes,
           attributes: attributes(entry["attributes"]),
           receive_count: count(entry["receive_count"]),
           sent_at: sent_at(entry["sent_at"])
         }}

      :error ->
        :error
    end
  end

  defp message(_entry), do: :error

  defp without_body(%{} = entry), do: Map.drop(entry, ["body", "body_base64"])
  defp without_body(entry), do: entry

  # A UTF-8 body comes as text, any other as base64.
  defp body(%{"body" => text}) when is_binary(text), do: {:ok, text}
  defp body(%{"body_base64" => encoded}) when is_binary(encoded), do: Base.decode64(encoded)
  defp body(_entry), do: :error

  defp attributes(%{} = attributes),
    do: for({name, value} <- attributes, is_binary(value), into: %{}, do: {name, value})

  defp attributes(_none), do: %{}

  defp count(count) when is_integer(count) and count > 0, do: count
  defp count(_count), do: nil

  defp sent_at(ms) when is_integer(ms) do
    case DateTime.from_unix(ms, :millisecond) do
      {:ok, at} -> at
      {:error, _reason} -> nil
    end
  end

  defp sent_at(_ms), do: nil

  @impl true
  def settle(session, verdicts) do
    entries =
      Enum.map(verdicts, fn
        {handle, :ack} -> %{"handle" => handle, "verdict" => "ack"}
        {handle, :reject} -> %{"handle" => handle, "verdict" => "reject"}
        {handle, {:retry, ms}} -> %{"handle" => handle, "verdict" => "retry", "delay_ms" => ms}
      end)

    results(session, "settle", %{"session" => session.id, "verdicts" => entries}, verdicts)
  end

  @impl true
  def extend(session, holds) do
    entries = Enum.map(holds, fn {handle, ms} -> %{"handle" => handle, "hold_ms" => ms} end)
    results(session, "extend", %{"session" => session.id, "holds" => entries}, holds)
  end

  # Each handle's answer, in the order asked. A call that failed answers
  # every handle with its failure; a member that is gone answers `gone`.
  defp results(session, verb, body, asked) do
    case call(session, verb, body, @call_timeout_ms) do
      {:ok, %{"results" => results}} when is_list(results) ->
        answered =
          for %{"handle" => handle} = result <- results, into: %{}, do: {handle, result(result)}

        {:ok,
         Enum.map(asked, fn {handle, _verdict} ->
           {handle,
            Map.get(
              answered,
              handle,
              {:error, "invalid_response", "host #{session.host}'s answer does not name it"}
            )}
         end)}

      {:ok, other} ->
        Logger.error(
          "Camel source #{session.source}: a #{verb} answered no results: #{inspect(other, limit: 5)}"
        )

        failed(
          asked,
          "invalid_response",
          "host #{session.host} answered a #{verb} with no results"
        )

      {:error, "session_lost", message} ->
        failed(asked, "gone", message)

      {:error, type, message} ->
        failed(asked, type, message)
    end
  end

  defp result(%{"ok" => true}), do: :ok

  defp result(%{"error" => %{"type" => type, "message" => message}})
       when is_binary(type) and is_binary(message),
       do: {:error, type, message}

  defp result(other), do: {:error, "invalid_response", "not a result: #{inspect(other)}"}

  defp failed(asked, type, message),
    do: {:ok, Enum.map(asked, fn {handle, _verdict} -> {handle, {:error, type, message}} end)}

  @impl true
  def close(session, reason) do
    case call(session, "close", %{"session" => session.id}, @call_timeout_ms) do
      {:ok, _answer} ->
        :ok

      {:error, type, message} ->
        Logger.warning(
          "Camel source #{session.source} on host #{session.host}: the close (#{inspect(reason)}) " <>
            "failed, its member gives back what it holds when its route stops: #{type}: #{message}"
        )
    end

    :ok
  end

  # A receive (said by its path) answered 2xx with no message.
  @impl true
  def empty_receive?(%{url: url}, %{status: status, body: body})
      when is_integer(status) and status in 200..299 and is_binary(body) do
    String.ends_with?(URI.parse(url).path || "", "/receive") and no_messages?(body)
  end

  def empty_receive?(_request, _response), do: false

  defp no_messages?(body) do
    case Jason.decode(body) do
      {:ok, %{"messages" => []}} -> true
      _other -> false
    end
  end

  # One call to the session's member: `{:ok, answer}` (the answer's JSON,
  # %{} when it has none) or a failure. The member is claimed for the call
  # (`Host.begin_http/1`), so a drain waits for it.
  defp call(session, verb, body, timeout_ms) do
    %{member: member} = session

    case Host.begin_http(member.pid) do
      {:ok, ref} ->
        try do
          if listening?(session),
            do: send_call(session, verb, body, timeout_ms),
            else: lost(session, verb)
        after
          Pool.checkin(%{pid: member.pid, ref: ref})
        end

      {:error, reason} ->
        Logger.warning(
          "Camel source #{session.source} on host #{session.host}: its member is not ready " <>
            "(#{inspect(reason)}) for #{verb}"
        )

        {:error, "session_lost",
         "the host member the source opened on is gone (#{inspect(reason)})"}
    end
  end

  # A member that started again since the open listens on another port,
  # with another token: what the source held there went back to the broker.
  defp listening?(%{member: member, tenant_id: tenant_id, host: host}),
    do:
      Pool.listening?(PluginHosts.key(tenant_id, host), member.port,
        registry: PluginHosts.pool_registry(Camel)
      )

  defp lost(session, verb) do
    Logger.warning(
      "Camel source #{session.source} on host #{session.host}: its member restarted since the " <>
        "open, so #{verb} is not sent"
    )

    {:error, "session_lost", "the host member the source opened on restarted"}
  end

  defp send_call(session, verb, body, timeout_ms) do
    %{member: member, context: context} = session

    request = %{
      method: "POST",
      url: url(session, verb),
      headers: [
        {"content-type", "application/json"},
        {"alternera-deadline-ms", Integer.to_string(timeout_ms)}
      ],
      body: Jason.encode!(body)
    }

    context
    |> Contract.call_context(timeout_ms)
    |> Outbound.call(request, upstream: Endpoint.upstream(Camel, member), timeout_ms: timeout_ms)
    |> answer(session, verb)
  end

  defp url(%{member: member, tenant_id: tenant_id, host: host, source: source}, verb) do
    Endpoint.origin(Camel, tenant_id, host, member.port, Endpoint.scheme(member.protocol)) <>
      "/sources/#{URI.encode(source, &URI.char_unreserved?/1)}/#{verb}"
  end

  defp answer({:ok, %{status: status, body: body}}, session, verb) do
    text = read_body(body)

    case {status, decode(text)} do
      {status, json} when status in 200..299 ->
        {:ok, json || %{}}

      {status, %{"error" => %{"type" => type, "message" => message}}} ->
        failure(session, verb, status, type, message)

      # The proxy's own answer to a dial that found no member on the
      # port: it restarted, and what it held went back.
      {status, _other} when status in [502, 503] and verb != "open" ->
        failure(
          session,
          verb,
          status,
          "session_lost",
          "the host member the source opened on is gone"
        )

      {status, _other} ->
        failure(session, verb, status, "http_status", "answered #{status}")
    end
  end

  defp answer({:error, type, message, _details}, session, verb),
    do: answer({:error, type, message}, session, verb)

  defp answer({:error, type, message}, session, verb) do
    Logger.warning(
      "Camel source #{session.source} on host #{session.host}: #{verb} failed: #{type}: #{message}"
    )

    {:error, type, message}
  end

  defp failure(session, verb, status, type, message) do
    Logger.warning(
      "Camel source #{session.source} on host #{session.host}: #{verb} answered #{status} " <>
        "#{type}: #{message}"
    )

    case {status, type} do
      {409, "unknown_session"} -> {:error, "session_lost", message}
      {_status, "session_lost"} -> {:error, "session_lost", message}
      # Another start of the member: another token.
      {401, _type} -> {:error, "session_lost", "the host member the source opened on restarted"}
      {404, "unknown_source"} -> {:error, "invalid_config", message}
      {409, "source_busy"} -> {:error, "source_busy", message}
      {409, _refused} -> {:error, "invalid_config", message}
      {504, _type} -> {:error, "timeout", message}
      {_status, type} -> {:error, "source_failed", "#{type}: #{message}"}
    end
  end

  defp decode(""), do: nil

  defp decode(text) do
    case Jason.decode(text) do
      {:ok, json} -> json
      {:error, _not_json} -> nil
    end
  end

  defp read_body(body) do
    body |> Body.wrap() |> Body.read()
  after
    Body.release(body)
  end
end
