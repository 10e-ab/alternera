defmodule AlterneraProxy.PluginHosts.HttpCall do
  @moduledoc """
  A plugin host step's call over a plugin host's HTTP channel: `POST
  /ops/<operation>` with the inputs as a JSON object, made as the plugin's
  own outbound call (`Plugin.Provisional.Outbound`, with `upstream:`) to the
  address `PluginHosts.Endpoint` names, under the suffix
  its kind claims (`PluginHosts.Kind`, `Plugin.Provisional.Upstream`).

  So the call is an exchange of its own, recorded with the exchange that
  made it as its parent and in its trace, and the forward side's upstream
  connections carry it. The member's token is one of the upstream's
  headers, not the call's: the forward side writes it as the request leaves.
  The host's `protocol` picks the scheme and the wire: HTTP/1.1 for `:http1`
  and `:https1`, HTTP/2 for `:http2` and `:https2`, where the forward side's
  H1→H2 bridge multiplexes many calls on one connection per member (h2c
  prior knowledge, or ALPN over TLS). A host speaks only that protocol, so
  the tenant's outbound settings and a Configuration step do not apply.

  ## A body

  A step with a `source` sends that body as it is, with its content type,
  and the inputs move to one request header, `Alternera-Inputs`: the same JSON
  object, every character past ASCII escaped (`\\uXXXX`) so the header stays
  a valid field value. The host hands the route the body as bytes (or, for
  a JSON content type, parsed) and the inputs as headers of the exchange. A
  field line cannot pass `Outbound.max_header_bytes/0`, so inputs
  that do not fit are refused here as `invalid_input`, before anything is
  sent.

  ## Headers and properties

  A Camel step's header and property rows (the step's extras,
  `PluginHosts.Step`) go beside the body, with or without a source, in
  `Alternera-Headers` and `Alternera-Properties`: JSON objects escaped as
  `Alternera-Inputs` is, each sent only when it holds a name and bounded
  by the same limit. The host makes them headers and properties of the
  exchange.

  The member is the pool's choice (`Pool.checkout/2`); the member counts the
  call as in flight until `Pool.checkin/1`, or until the caller dies.

  ## Another node

  When this node runs no pool of the host, the call goes whole to a node
  whose host serves HTTP and whose entry lets the tenant call it
  (`PluginHosts.Cluster`), one with a ready member first, else one that
  starts a member within the call's deadline; that node checks its own
  entry again and makes the call, so the exchange is recorded there. The
  step's context goes without the bodies its requests and responses hold
  (the call reads none of them). A body spooled to a file here travels as its bytes, up to
  8 MiB; a larger one is refused as `invalid_input`. A forwarded call is
  not forwarded again, and a node that runs the host never forwards.

  ## The answer

  A 2xx answer is `{:ok, body, content_type}`: a JSON body decoded, text
  as text, anything else as its bytes, and a 204 as nil. Any other status
  carries the host's `{"error": {"type", "message"}}` and maps to the
  step's error kinds:

  | Status | Kind |
  |---|---|
  | 400, 413 | `invalid_input` |
  | 401 | `unavailable` (the token was refused) |
  | 504 | `timeout` |
  | any other | the operation's failure, `{:op_failed, type, message, details}` as a frame reply's, `details` the rest of the error object (`PluginHosts.Step` makes the step's error of it) |

  A failed call that never got an answer keeps the outbound call's kind
  (`timeout`, `connection`, `unavailable`).

  A Camel host sends the route's answer headers beside the body, in
  `Alternera-Answer-Headers`, a JSON object escaped as the inputs are; one
  past 8000 bytes it leaves out and names in
  `Alternera-Answer-Headers-Omitted`. `answer_headers/3` reads them for a
  step that offers them (`PluginHosts.Step.outputs/1`). It sends the
  route's trace in `Alternera-Trace` (`trace/3`); a failure carries its
  trace in the error object.

  A call of a written document (`PluginHosts.Definition`) names its hash in
  `Alternera-Definition`. A member that does not hold it answers 404
  `unknown_definition`; the document then goes to that member over its
  frame channel (`Host.define/3`) and the call is sent again, once, so the
  step's summary lists two calls.
  """

  require Logger

  alias AlterneraProxy.Plugin.Body
  alias AlterneraProxy.Plugin.Provisional.Outbound
  alias AlterneraProxy.PluginHosts
  alias AlterneraProxy.PluginHosts.{Cluster, Definition, Endpoint, Host, Pool}

  @forward_body_bytes 8 * 1024 * 1024
  @http_protocols [:http1, :http2, :https1, :https2]
  @inputs_header "alternera-inputs"
  @definition_header "alternera-definition"
  @trace_header "alternera-trace"
  @extra_headers %{"headers" => "alternera-headers", "properties" => "alternera-properties"}

  @doc """
  Calls `op` on `kind`'s host `name` with `input`, the input object and the
  extras beside it (`{fields, extras}`, extras keyed `"headers"` and
  `"properties"`) and, when the step has a source,
  `body` (`{content, content_type}`), for the step's `context`, within
  `deadline_ms`. Returns the result, the call records for the step's
  summary (`calls`, as a Request step's), and the call as sent and
  answered (`%{request, response}`; nil when nothing was sent), from which the step builds its `record`.
  Option: `:definition`, the `PluginHosts.Definition` `op` is in.
  """
  @spec call(
          module(),
          String.t(),
          String.t(),
          term(),
          {binary() | Body.t(), String.t()} | nil,
          map(),
          pos_integer(),
          keyword()
        ) ::
          {{:ok, term(), String.t() | nil}
           | {:error, String.t(), String.t()}
           | {:error, {:op_failed, String.t(), String.t(), map()}}, [map()], map() | nil}
  def call(kind, name, op, input, body, context, deadline_ms, opts \\ []) do
    forwarded? = is_map_key(context, :forwarded_from)
    tenant_id = Map.get(context, :tenant_id)

    cond do
      PluginHosts.local?(kind, name) and forwarded? and
          not PluginHosts.allowed_here?(kind, name, tenant_id) ->
        {{:error, "unavailable",
          "plugin host #{name} is not available to this tenant on the node that runs it"}, [],
         nil}

      PluginHosts.here?(kind, name, tenant_id) or forwarded? ->
        # A pool running no member starts one within the deadline
        # (`Pool.checkout/2`); the call has what is left of it.
        checkout =
          Pool.checkout(name, registry: PluginHosts.pool_registry(kind), deadline_ms: deadline_ms)

        left =
          case checkout do
            {:ok, %{left_ms: left}} -> left
            {:error, _reason} -> deadline_ms
          end

        call_member(checkout, {kind, name, op}, input, body, context, left, opts)

      true ->
        forward({kind, name, op}, input, body, context, deadline_ms, opts)
    end
  end

  # The call goes to a node whose host serves HTTP and lets the tenant
  # call it; that node makes it, so it is recorded there. A spooled body
  # is a file on this node: it travels as its bytes, up to 8 MiB.
  defp forward({kind, name, op}, input, body, context, deadline_ms, opts) do
    tenant_id = Map.get(context, :tenant_id)
    nodes = Cluster.nodes(kind, name, tenant_id, &(&1.protocol in @http_protocols))

    with {:ok, nodes} <- forward_nodes(nodes, kind, name),
         {:ok, body} <- carried(body, name) do
      args = [kind, name, op, input, body, sent_context(context), deadline_ms, opts]

      case Cluster.forward(nodes, name, {__MODULE__, :call}, args, deadline_ms) do
        {:ok, answered} ->
          answered

        {:error, :timeout} ->
          {{:error, "timeout", "plugin host #{name} did not answer #{op} in time"}, [], nil}

        {:error, :remote_failed} ->
          {{:error, "unavailable",
            "the node that has plugin host #{name} failed the call; its log says why"}, [], nil}

        {:error, :no_ready_host} ->
          unavailable(name)
      end
    end
  end

  defp forward_nodes([], kind, name) do
    if Cluster.nodes(kind, name) == [] do
      unavailable(name)
    else
      Logger.warning(
        "Plugin host #{name}: no node that has it serves HTTP and lets the tenant call it"
      )

      {{:error, "unavailable",
        "plugin host #{name} is not available to this tenant over HTTP on any node"}, [], nil}
    end
  end

  defp forward_nodes(nodes, _kind, _name), do: {:ok, nodes}

  # No node has the host serving HTTP, or none that has it could be reached.
  defp unavailable(name),
    do:
      {{:error, "unavailable",
        "no node that could be reached has plugin host #{name} serving HTTP"}, [], nil}

  @doc false
  # What the other node needs of the step's context to make the call
  # (`Plugin.Provisional.Outbound`): the context without the bodies its
  # requests and responses hold, two levels down, which the call does not
  # read and which could be any size. Marked, so it is never forwarded again.
  def sent_context(context) do
    context
    |> Map.new(fn {key, value} -> {key, without_bodies(value, 2)} end)
    |> Map.put(:forwarded_from, node())
  end

  @large_bytes 65_536

  defp without_bodies(%{} = map, depth) when not is_struct(map) and depth > 0 do
    for {key, value} <- map,
        not body?(key, value),
        into: %{},
        do: {key, without_bodies(value, depth - 1)}
  end

  defp without_bodies(value, _depth), do: value

  defp body?(key, _value) when key in [:body, :response, :response_body, :raw_body], do: true
  defp body?(_key, value) when is_binary(value), do: byte_size(value) > @large_bytes
  defp body?(_key, value), do: Body.handle?(value)

  defp carried(nil, _name), do: {:ok, nil}

  defp carried({content, content_type}, _name) when is_binary(content),
    do: {:ok, {content, content_type}}

  defp carried({content, content_type}, name) do
    if Body.size(content) <= @forward_body_bytes do
      {:ok, {Body.read(content), content_type}}
    else
      Logger.warning(
        "Plugin host #{name}: a body of #{Body.size(content)} bytes is past the " <>
          "#{@forward_body_bytes} bytes a call to another node carries"
      )

      {{:error, "invalid_input",
        "plugin host #{name} runs on another node, and a call there carries at most " <>
          "#{@forward_body_bytes} bytes of body; this one is #{Body.size(content)}"}, [], nil}
    end
  end

  defp call_member(checkout, {kind, name, op}, input, body, context, deadline_ms, opts) do
    definition = Keyword.get(opts, :definition)

    case checkout do
      {:ok, member} ->
        try do
          started = now()
          payload = {input, body, definition}

          case send_call({kind, name}, op, payload, context, deadline_ms, member) do
            {{:error, reason}, _calls, _exchanged} = first ->
              if definition && Definition.unknown?(reason),
                do:
                  define_and_retry(
                    first,
                    {kind, name, op, payload},
                    context,
                    {started, deadline_ms},
                    member
                  ),
                else: first

            answered ->
              answered
          end
        after
          Pool.checkin(member)
        end

      {:error, :no_ready_host} ->
        {{:error, "unavailable", "plugin host #{name} has no ready member serving HTTP"}, [], nil}
    end
  end

  # The member did not hold the document: it gets it over its frame
  # channel, and the call goes again, the first call's record kept.
  defp define_and_retry(
         {_result, calls, _exchanged} = first,
         {kind, name, op, {_input, _body, definition} = payload},
         context,
         {started, deadline_ms},
         member
       ) do
    left = deadline_ms - (now() - started)

    with true <- left > 0,
         {:ok, _defined} <-
           Host.define(member.pid, Definition.frame(definition), deadline_ms: left),
         left when left > 0 <- deadline_ms - (now() - started) do
      {result, more, exchanged} = send_call({kind, name}, op, payload, context, left, member)
      {result, calls ++ more, exchanged}
    else
      {:error, reason} ->
        # The host scrubs its refusal; this is the proxy's own guard.
        reason = Definition.scrub(reason, definition)

        Logger.warning(
          "Plugin host #{name}: defining the document of #{op} failed: #{inspect(reason)}"
        )

        {_result, _calls, exchanged} = first
        {{:error, define_error(reason, name)}, calls, exchanged}

      _out_of_time ->
        {_result, _calls, exchanged} = first

        {{:error, "timeout", "plugin host #{name} did not answer #{op} in time"}, calls,
         exchanged}
    end
  end

  defp define_error({:op_failed, _type, _message, _details} = failed, _name), do: failed

  defp define_error(reason, name),
    do:
      {:op_failed, "unavailable",
       "plugin host #{name} could not take the document: #{inspect(reason)}", %{}}

  defp now, do: System.monotonic_time(:millisecond)

  defp send_call({kind, name}, op, payload, context, deadline_ms, member) do
    case content(payload) do
      {:ok, content, headers} ->
        # The member is this node's, of the tenant's host.
        member = Map.put(member, :protocol, PluginHosts.protocol(kind, name, context[:tenant_id]))

        {kind, name}
        |> request(op, {content, headers}, deadline_ms, member)
        |> exchange(context, deadline_ms, {kind, name, op, member})

      {:error, message} ->
        {{:error, "invalid_input", message}, [], nil}
    end
  end

  defp request({kind, name}, op, {content, headers}, deadline_ms, member) do
    %{
      method: "POST",
      url: Endpoint.url(kind, name, member.port, op, scheme(member.protocol)),
      headers: headers ++ [{"alternera-deadline-ms", Integer.to_string(deadline_ms)}],
      body: content
    }
  end

  # The member's token leaves as the request does, never in the call's
  # headers, where a forward pipeline could read it and the recording keep it.
  defp upstream(kind, _name, member) do
    %{
      plugin: kind,
      protocol: if(member.protocol in [:http2, :https2], do: :http2, else: :http1),
      headers: [{Endpoint.token_header(), member.token}]
    }
  end

  defp scheme(protocol) when protocol in [:https1, :https2], do: "https"
  defp scheme(_protocol), do: "http"

  defp exchange(request, context, deadline_ms, {kind, name, op, member}) do
    started = System.monotonic_time(:microsecond)

    result =
      Outbound.call(context, request,
        upstream: upstream(kind, name, member),
        timeout_ms: deadline_ms
      )

    record = call_record(request, result, System.monotonic_time(:microsecond) - started)
    {answer, response} = answered(result, name, op)
    {answer, [record], %{request: request, response: response}}
  end

  # Without a source the inputs are the body; with one they are a header.
  # The extras are headers either way.
  # The definition, when the call is of a written document, is one more.
  defp content({input, body, %Definition{hash: hash}}) do
    with {:ok, content, headers} <- content({input, body}),
         do: {:ok, content, headers ++ [{@definition_header, hash}]}
  end

  defp content({input, body, nil}), do: content({input, body})

  defp content({{input, extras}, nil}) do
    with {:ok, json} <- encode(input, []),
         {:ok, extra} <- extra_headers(extras),
         do: {:ok, json, [{"content-type", "application/json"} | extra]}
  end

  # An empty input object beside extras says nothing: it is left out.
  defp content({{input, extras}, {body, content_type}}) when input == %{} and extras != %{} do
    with {:ok, extra} <- extra_headers(extras),
         do: {:ok, body, [{"content-type", content_type} | extra]}
  end

  defp content({{input, extras}, {body, content_type}}) do
    with {:ok, inputs} <- json_header(@inputs_header, input),
         {:ok, extra} <- extra_headers(extras),
         do: {:ok, body, [{"content-type", content_type}, inputs | extra]}
  end

  defp extra_headers(extras) do
    extras
    |> Enum.sort()
    |> Enum.reduce_while({:ok, []}, fn {key, values}, {:ok, acc} ->
      case json_header(Map.fetch!(@extra_headers, key), values) do
        {:ok, header} -> {:cont, {:ok, acc ++ [header]}}
        {:error, _message} = error -> {:halt, error}
      end
    end)
  end

  defp json_header(name, value) do
    with {:ok, json} <- encode(value, escape: :unicode_safe),
         :ok <- fits_header(name, json),
         do: {:ok, {name, json}}
  end

  defp fits_header(name, json) do
    limit = Outbound.max_header_bytes() - byte_size(name <> ": ")

    if byte_size(json) <= limit do
      :ok
    else
      Logger.warning(
        "Plugin host call: #{name} of #{byte_size(json)} bytes does not fit a header"
      )

      {:error,
       "the inputs sent in the #{name} header are #{byte_size(json)} bytes as JSON, past " <>
         "the #{limit} bytes one header holds; send less, or put it in the source"}
    end
  end

  # `:json` refuses text that is not UTF-8, which Jason would send as it is;
  # Jason escapes past ASCII for the header.
  defp encode(input, []) do
    {:ok, IO.iodata_to_binary(:json.encode(input))}
  rescue
    error ->
      Logger.warning("Plugin host call: the input is not JSON: #{Exception.message(error)}")
      {:error, "the input cannot be sent as JSON (#{Exception.message(error)})"}
  end

  defp encode(input, opts) do
    with {:ok, _utf8} <- encode(input, []), do: {:ok, Jason.encode!(input, opts)}
  rescue
    error ->
      Logger.warning("Plugin host call: the input is not JSON: #{Exception.message(error)}")
      {:error, "the input cannot be sent as JSON (#{Exception.message(error)})"}
  end

  # The answer, and the response as it came (its body read once).
  defp answered({:ok, %{status: status} = response}, name, op) do
    body = read_body(response.body)
    answer = answer(status, header(response.headers, "content-type"), body, name, op)

    {answer,
     %{status: status, headers: response.headers, body: body, exchange_id: response.exchange_id}}
  end

  defp answered(error, name, op), do: {answer(error, name, op), nil}

  defp answer({:error, type, message}, name, op) do
    Logger.warning("Plugin host call #{name} #{op} failed: #{type}: #{message}")
    {:error, type, message}
  end

  @doc """
  The answer's headers a Camel host sends in `Alternera-Answer-Headers`, of
  the response `headers` (`[{name, value}]`): an object of lower-case names
  to text (`header_object/2`), empty when there is none. A host that left
  them out for their size (`Alternera-Answer-Headers-Omitted`), or sent
  what is not a JSON object, gives none, logged.
  """
  @spec answer_headers([{String.t(), String.t()}], String.t(), String.t()) :: map()
  def answer_headers(headers, name, op) do
    label = "Plugin host call #{name} #{op}"

    case {header(headers, "alternera-answer-headers"),
          header(headers, "alternera-answer-headers-omitted")} do
      {nil, nil} ->
        %{}

      {nil, size} ->
        Logger.warning("#{label}: the host left out the answer's headers (#{size} bytes as JSON)")
        %{}

      {json, _omitted} ->
        case JSON.decode(json) do
          {:ok, %{} = object} ->
            header_object(object, label)

          other ->
            Logger.warning("#{label}: answer headers are not a JSON object: #{inspect(other)}")
            %{}
        end
    end
  end

  @doc """
  An object of answer headers as a step's `headers` output takes it: each
  name lower-cased, a value that is not text left out (logged), and a name
  sent in two cases joined with `", "`, as a header sent twice is.
  """
  @spec header_object(map(), String.t()) :: %{String.t() => String.t()}
  def header_object(object, label) do
    object
    |> Enum.sort()
    |> Enum.reduce(%{}, fn
      {name, value}, acc when is_binary(name) and is_binary(value) ->
        Map.update(acc, String.downcase(name), value, &(&1 <> ", " <> value))

      {name, value}, acc ->
        Logger.warning("#{label}: answer header #{inspect(name)} is not text: #{inspect(value)}")
        acc
    end)
  end

  @doc """
  The step's result for an answer with `status`, `content_type` and `body`
  from host `name`'s operation `op` (see "The answer"): what a call gets,
  and what a recorded call replays (`PluginHosts.Step.replay_recorded/3`).
  """
  @spec answer(integer(), String.t() | nil, binary(), String.t(), String.t()) ::
          {:ok, term(), String.t() | nil}
          | {:error, String.t(), String.t()}
          | {:error, {:op_failed, String.t(), String.t(), map()}}
  def answer(status, content_type, body, name, op) do
    cond do
      status == 204 -> {:ok, nil, nil}
      status in 200..299 -> decode(body, content_type)
      true -> refused(status, body, name, op)
    end
  end

  defp decode(body, content_type) do
    if is_binary(content_type) and String.contains?(String.downcase(content_type), "json") do
      case JSON.decode(body) do
        {:ok, value} ->
          {:ok, value, content_type}

        {:error, reason} ->
          Logger.warning(
            "Plugin host call: the answer is not the JSON it says it is: #{inspect(reason)}"
          )

          {:error, "operation_failed", "the answer says JSON but is not"}
      end
    else
      {:ok, body, content_type}
    end
  end

  defp refused(status, body, name, op) do
    {type, message, details} =
      case JSON.decode(body) do
        {:ok, %{"error" => %{"type" => type, "message" => message} = error}}
        when is_binary(type) and is_binary(message) ->
          {type, message, Map.drop(error, ["type", "message"])}

        _other ->
          {"http_#{status}", "#{name} #{op} answered #{status}", %{}}
      end

    Logger.warning("Plugin host call #{name} #{op} answered #{status}: #{type}: #{message}")

    case status do
      status when status in [400, 413] -> {:error, "invalid_input", "#{type}: #{message}"}
      401 -> {:error, "unavailable", "plugin host #{name} refused the call's token"}
      504 -> {:error, "timeout", "#{name} #{op} did not answer in time"}
      _other -> {:error, {:op_failed, type, message, details}}
    end
  end

  @doc """
  The trace a host sent beside a 2xx answer, from its `Alternera-Trace`
  header (`{"trace": [...], "trace_omitted": n}`): that object, or `%{}`
  without one. One that is not that JSON is logged and left out.
  """
  @spec trace([{String.t(), String.t()}], String.t(), String.t()) :: map()
  def trace(headers, name, op) do
    case header(headers, @trace_header) do
      nil ->
        %{}

      json ->
        case JSON.decode(json) do
          {:ok, %{"trace" => steps} = trace} when is_list(steps) ->
            Map.take(trace, ["trace", "trace_omitted"])

          other ->
            Logger.warning(
              "Plugin host call #{name} #{op}: a trace that is not one: #{inspect(other)}"
            )

            %{}
        end
    end
  end

  # A response read past the spool threshold arrives as a file the caller
  # releases (`Plugin.Provisional.Outbound`); it is under the cap, so it is read whole.
  defp read_body(body) when is_binary(body), do: body

  defp read_body(body) do
    Body.read(body)
  after
    Body.release(body)
  end

  defp call_record(call, result, time_us) do
    {status, exchange_id} =
      case result do
        {:ok, response} -> {response.status, response.exchange_id}
        {:error, _type, _message} -> {nil, nil}
      end

    %{
      exchange_id: exchange_id,
      method: call.method,
      url: call.url,
      status: status,
      time_ms: div(time_us, 1000),
      time_us: time_us,
      attempt: 1
    }
  end

  defp header(headers, name) do
    Enum.find_value(headers, fn {key, value} -> if String.downcase(key) == name, do: value end)
  end
end
