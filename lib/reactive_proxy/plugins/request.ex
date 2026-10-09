defmodule ReactiveProxy.Plugins.Request do
  @moduledoc """
  Calls an HTTP or HTTPS service and writes its response body into the
  exchange (FR-040 to FR-057). Settings:

      %{"method" => "POST",
        "url" => "https://api.example.com/v2/translate?lang=${var.lang}",
        "headers" => [%{"name" => "Accept", "value" => "application/json"}],
        "source" => %{"in" => "request_body"},
        "target" => %{"in" => "vars", "name" => "translation"},
        "proxy_user_id" => "0192…",
        "success_statuses" => ["2xx"],
        "follow_redirects" => false,
        "retry" => %{"max_attempts" => 3, "delay_ms" => 200, "backoff" => "exponential",
                     "on" => ["5xx", "connection", "timeout"]}}

  ## The call

  The URL's scheme, host and port are fixed in the settings; only its path
  and query may hold templates (`${var.lang}`), resolved against the
  exchange (FR-041). Header values may hold templates too (FR-040). The
  `source`, when set, is the body sent; a value that is not text is sent
  as JSON. The response body is written to the `target`, a
  `Plugins.Location`, as a Transform step writes its result: a whole body
  as it came, a JSON path or a variable as JSON when the body is JSON
  (FR-042). The direction bounds both (`Location.allowed/3`).

  The call goes to the forward side as the proxy user `proxy_user_id`
  names, in process (`Proxy.ForwardCall`): forward-side pipelines matched
  on the service's host and that user run on it and add the service's
  credentials, so the step holds none (FR-045, FR-047); the outbound
  controls apply (FR-043); the call is recorded as an exchange of its own,
  linked to this one (FR-050). The user must be of the tenant, active and
  granted to pipelines ("pipelines may act as this user"), checked at
  save; a grant removed later fails the step with `not_found` (FR-045a).

  ## Results and errors

  A status in `success_statuses` (default `["2xx"]`; entries are `"2xx"`,
  `"201"` or `"200-204"`) writes the target. Any other status fails with
  `http_status`, the status in `error.status` (FR-048). A failed call
  keeps its type: `blocked`, `connection`, `tls`, `timeout`,
  `unavailable`, `forward_pipeline_failed`, `not_found`,
  `depth_exceeded`, `invalid_request` (a resolved header holds a line
  break or NUL, or a URL value a `.` or `..` segment) (FR-055). A redirect is a status like any other unless
  `follow_redirects` is on, which follows at most five redirects to the
  same origin, each a call of its own (FR-044).

  `retry` re-sends the call: at most `max_attempts` attempts, `delay_ms`
  between them growing by `backoff`, on the outcomes `on` lists (`5xx`,
  `4xx`, `connection`, `timeout`, `unavailable`, `tls`). Every attempt and
  delay counts against the step's timeout (FR-046). The forward side does
  not retry a call again (one level).

  The summary carries `calls` (each call's exchange id, method, URL,
  status, time and attempt) and `attempts` (FR-050).

  ## Running

  The step waits on the network, so it runs in a task of its own
  (`run_in_task?/1`) that the runner kills at the step's time left
  (`stoppable?/1`). In a request phase that runs provisionally, to decide
  from the head whether the body must be read, it sends nothing and asks
  for the deciding pass (FR-057): a Request step in On receive costs the
  body read when the tenant matches on bodies.
  """

  use ReactiveProxy.Plugin,
    id: "request",
    directional: true,
    name: "Request",
    description:
      "Calls an HTTP or HTTPS service as a proxy user and writes its response into the exchange.",
    feature: nil

  require Logger

  alias ReactiveProxy.Plugins.JsonPath
  alias ReactiveProxy.Plugins.Location
  alias ReactiveProxy.Plugins.Template
  alias ReactiveProxy.Proxy.ForwardCall

  @methods ~w(GET POST PUT PATCH DELETE HEAD OPTIONS)
  @backoffs ~w(none linear exponential)
  @retry_on ~w(5xx 4xx connection timeout unavailable tls)
  @max_attempts 5
  @max_delay_ms 10_000
  @max_redirects 5
  @redirect_statuses [301, 302, 303, 307, 308]

  # Headers the call is framed with; a step may not set them.
  @framing_headers ForwardCall.framing_headers()

  @impl true
  def init(settings) when is_map(settings) do
    direction = direction(settings)

    with {:ok, method} <- method(settings),
         {:ok, origin, rest} <- url(settings),
         {:ok, headers} <- headers(settings),
         {:ok, source} <- location(settings, "source", direction, :read),
         {:ok, target} <- location(settings, "target", direction, :write),
         {:ok, user} <- proxy_user(settings),
         {:ok, statuses} <- success_statuses(settings),
         {:ok, follow?} <- follow_redirects(settings),
         {:ok, retry} <- retry(settings) do
      {:ok,
       %{
         direction: direction,
         method: method,
         origin: origin,
         path: rest,
         headers: headers,
         source: source,
         target: target,
         proxy_user_id: user,
         success_statuses: statuses,
         follow_redirects: follow?,
         retry: retry
       }}
    else
      {:error, message} -> {:error, ["Request: " <> message]}
    end
  end

  def init(_settings), do: {:error, ["Request: settings are an object"]}

  defp direction(settings) do
    case Map.get(settings, "direction") do
      "response" -> :response
      _ -> :request
    end
  end

  defp method(settings) do
    case Map.get(settings, "method", "GET") do
      method when method in @methods -> {:ok, method}
      other -> {:error, "method #{inspect(other)} is not one of #{Enum.join(@methods, ", ")}"}
    end
  end

  # The scheme, host and port are fixed (FR-041): no template before the
  # path. The rest is kept as a template.
  defp url(settings) do
    with url when is_binary(url) <- Map.get(settings, "url"),
         [_, scheme, authority, rest] <-
           Regex.run(~r{\A(https?)://([^/?#]+)(.*)\z}s, url) || :not_http,
         false <- String.contains?(authority, "${"),
         false <- String.contains?(authority, "@") && :userinfo,
         {:ok, %URI{host: host}} when is_binary(host) and host != "" <-
           URI.new("#{scheme}://#{authority}/") do
      {:ok, "#{scheme}://#{authority}", if(rest == "", do: "/", else: rest)}
    else
      nil ->
        {:error, "url is required"}

      :not_http ->
        {:error, "url must be an http:// or https:// URL with a host"}

      true ->
        {:error, "the url's scheme, host and port are fixed: only the path and query take ${…}"}

      :userinfo ->
        {:error,
         "the url carries user:password@: a forward-side pipeline adds the service's credentials"}

      _ ->
        {:error, "url must be an http:// or https:// URL with a host"}
    end
  end

  @doc "The fixed origin of a URL the settings hold, or nil (the editor's check)."
  @spec origin(term()) :: String.t() | nil
  def origin(url) do
    case url(%{"url" => url}) do
      {:ok, origin, _rest} -> origin
      {:error, _message} -> nil
    end
  end

  defp headers(settings) do
    settings
    |> Map.get("headers", [])
    |> case do
      list when is_list(list) -> Enum.reduce_while(list, {:ok, []}, &header/2)
      _ -> {:error, "headers is a list of {name, value} objects"}
    end
    |> case do
      {:ok, headers} -> {:ok, Enum.reverse(headers)}
      error -> error
    end
  end

  defp header(%{"name" => name} = entry, {:ok, acc}) when is_binary(name) do
    value = Map.get(entry, "value", "")
    name = String.trim(name)

    cond do
      not Regex.match?(~r/\A[!#$%&'*+\-.^_`|~0-9A-Za-z]+\z/, name) ->
        {:halt, {:error, "header name #{inspect(name)} is not a token"}}

      String.downcase(name) in @framing_headers ->
        {:halt, {:error, "header #{name} is the proxy's to set"}}

      not is_binary(value) ->
        {:halt, {:error, "header #{name} has a value that is not text"}}

      true ->
        {:cont, {:ok, [{name, value} | acc]}}
    end
  end

  defp header(_entry, _acc), do: {:halt, {:error, "a header is a {name, value} object"}}

  defp location(settings, key, direction, access) do
    case Map.get(settings, key) do
      nil when key == "source" ->
        {:ok, nil}

      nil ->
        {:error, "target is required: where the response body is written"}

      %{} = loc ->
        with {:ok, location} <- Location.parse(loc),
             :ok <- Location.allowed(location, direction, access) do
          {:ok, location}
        else
          {:error, message} -> {:error, "#{key}: #{message}"}
        end

      _ ->
        {:error, "#{key} is a location object"}
    end
  end

  defp proxy_user(settings) do
    case Map.get(settings, "proxy_user_id") do
      id when is_binary(id) ->
        case Ecto.UUID.cast(String.trim(id)) do
          {:ok, uuid} -> {:ok, uuid}
          :error -> {:error, "proxy_user_id is not a proxy user's id"}
        end

      _ ->
        {:error, "proxy_user_id is required: the proxy user the call is made as"}
    end
  end

  defp success_statuses(settings) do
    case Map.get(settings, "success_statuses", ["2xx"]) do
      [_ | _] = entries ->
        Enum.reduce_while(entries, {:ok, []}, fn entry, {:ok, acc} ->
          case status_range(entry) do
            {:ok, range} ->
              {:cont, {:ok, acc ++ [range]}}

            :error ->
              {:halt, {:error, "success status #{inspect(entry)} is not 2xx, 201 or 200-204"}}
          end
        end)

      _ ->
        {:error, "success_statuses is a non-empty list"}
    end
  end

  defp status_range(entry) when is_integer(entry) and entry in 100..599, do: {:ok, entry..entry}

  defp status_range(entry) when is_binary(entry) do
    entry = String.trim(entry)

    cond do
      Regex.match?(~r/\A[1-5]xx\z/i, entry) ->
        first = String.to_integer(String.first(entry)) * 100
        {:ok, first..(first + 99)}

      match = Regex.run(~r/\A(\d{3})\s*-\s*(\d{3})\z/, entry) ->
        [_, a, b] = match
        {a, b} = {String.to_integer(a), String.to_integer(b)}
        if a in 100..599 and b in a..599, do: {:ok, a..b}, else: :error

      Regex.match?(~r/\A\d{3}\z/, entry) ->
        status_range(String.to_integer(entry))

      true ->
        :error
    end
  end

  defp status_range(_entry), do: :error

  defp follow_redirects(settings) do
    case Map.get(settings, "follow_redirects", false) do
      flag when is_boolean(flag) -> {:ok, flag}
      _ -> {:error, "follow_redirects is true or false"}
    end
  end

  defp retry(settings) do
    case Map.get(settings, "retry") do
      nil ->
        {:ok, %{max_attempts: 1, delay_ms: 0, backoff: "none", on: []}}

      %{} = retry ->
        max = Map.get(retry, "max_attempts", 1)
        delay = Map.get(retry, "delay_ms", 0)
        backoff = Map.get(retry, "backoff", "none")
        on = Map.get(retry, "on", ["5xx", "connection", "timeout"])

        cond do
          not (is_integer(max) and max in 1..@max_attempts) ->
            {:error, "retry max_attempts is 1 to #{@max_attempts}"}

          not (is_integer(delay) and delay in 0..@max_delay_ms) ->
            {:error, "retry delay_ms is 0 to #{@max_delay_ms}"}

          backoff not in @backoffs ->
            {:error, "retry backoff is one of #{Enum.join(@backoffs, ", ")}"}

          not (is_list(on) and Enum.all?(on, &(&1 in @retry_on))) ->
            {:error, "retry on lists outcomes of #{Enum.join(@retry_on, ", ")}"}

          true ->
            {:ok, %{max_attempts: max, delay_ms: delay, backoff: backoff, on: on}}
        end

      _ ->
        {:error, "retry is an object"}
    end
  end

  ## The runner's view of the step

  # A step whose source or target is its direction's body runs in that body
  # phase, as Transform does; any other in its head phase.
  @impl true
  def requirements(%{direction: direction} = opts) do
    own = own_body(direction)

    if Location.body(opts.target || %{in: :vars}) == own or
         (opts.source && Location.body(opts.source) == own),
       do: [own],
       else: [direction]
  end

  defp own_body(:request), do: :request_body
  defp own_body(:response), do: :response_body

  @impl true
  def exchange?(_opts), do: true

  @impl true
  def keeps_request_body?(%{direction: :response, source: source}) when is_map(source),
    do: Location.body(source) == :request_body

  def keeps_request_body?(_opts), do: false

  @impl true
  def stoppable?(_opts), do: true

  @impl true
  def run_in_task?(_opts), do: true

  @impl true
  def calls(_opts), do: []

  @impl true
  def request(request, opts, context), do: head(request, opts, context)

  @impl true
  def response(response, opts, context), do: head(response, opts, context)

  @impl true
  def request_body(body, opts, context), do: body(body, opts, context)

  @impl true
  def response_body(body, opts, context), do: body(body, opts, context)

  defp head(message, opts, context) do
    cond do
      Map.get(context, :provisional?) == true ->
        {:cont, message, %{summary: %{deferred: true, needs_body: true}}}

      Map.get(context, :dry_run?) == true ->
        {:cont, message, %{summary: would_call(opts, context)}}

      true ->
        case call(opts, context) do
          {:ok, writes, summary} -> {:cont, message, %{summary: summary, writes: writes}}
          error -> error
        end
    end
  end

  defp body(body, opts, context) do
    if Map.get(context, :dry_run?) == true do
      {:ok, body, would_call(opts, context)}
    else
      case call(opts, context) do
        {:ok, writes, summary} -> {:ok, body, summary, %{writes: writes}}
        error -> error
      end
    end
  end

  # A preview sends nothing: the step says what it would call, and as whom.
  defp would_call(opts, context) do
    view = Map.get(context, :view) || Location.empty_view()

    url =
      case resolve_path(opts.path, view) do
        {:ok, path} -> opts.origin <> path
        {:error, _type, message} -> "(#{message})"
      end

    %{
      would_call: "#{opts.method} #{url}",
      as_proxy_user_id: opts.proxy_user_id,
      target: Location.describe(opts.target)
    }
  end

  ## The call

  defp call(opts, context) do
    view = Map.get(context, :view) || Location.empty_view()
    deadline = System.monotonic_time(:millisecond) + Map.get(context, :time_left_ms, 10_000)

    with {:ok, path} <- resolve_path(opts.path, view),
         {:ok, body, content_type} <- outgoing_body(opts.source, view) do
      request = %{
        method: opts.method,
        url: opts.origin <> path,
        headers: outgoing_headers(opts.headers, content_type, view),
        body: body,
        tenant_id: Map.get(context, :tenant_id),
        proxy_user_id: opts.proxy_user_id,
        parent_exchange_id: exchange_id(view),
        depth: Map.get(context, :call_depth, 0) + 1
      }

      {result, calls} = attempts(request, opts, deadline, 1, [])
      summary = %{calls: Enum.reverse(calls), attempts: length(calls)}

      case result do
        {:ok, response} ->
          {:ok, [{opts.target, written_value(opts.target, response)}],
           Map.put(summary, :status, response.status)}

        # The contract's failure carries a status only when there is one.
        {:error, type, message, nil} ->
          {:error, type, message}

        {:error, type, message, status} ->
          {:error, type, message, status}
      end
    end
  end

  # Each `${…}` in the path and query is resolved on its own and
  # percent-encoded, so a `#`, `?`, a space, `&` or `=` in a value stays
  # data and cannot end the path or start a query parameter. `/` is kept,
  # so `${path}` reads as a path. A value with a `.` or `..` segment is
  # refused (`invalid_request`): encoding its dots would not stop a service
  # that decodes before it resolves them from reaching another path. The
  # text around the templates is sent as written.
  defp resolve_path(path, view) do
    parts =
      ~r/\$\{[^}]*\}/
      |> Regex.split(path, include_captures: true)
      |> Enum.map(fn
        "${" <> _ = template -> {:value, Template.resolve(template, view)}
        text -> {:text, text}
      end)

    if Enum.any?(parts, &dot_segment?/1) do
      {:error, "invalid_request", "a template value in the URL holds a . or .. segment"}
    else
      resolved =
        Enum.map_join(parts, fn
          {:value, value} -> encode_value(value)
          {:text, text} -> text
        end)

      {:ok, if(String.starts_with?(resolved, ["/", "?"]), do: resolved, else: "/" <> resolved)}
    end
  end

  defp dot_segment?({:value, value}),
    do: Enum.any?(String.split(value, "/"), &(&1 in [".", ".."]))

  defp dot_segment?({:text, _text}), do: false

  defp encode_value(value), do: URI.encode(value, &(URI.char_unreserved?(&1) or &1 == ?/))

  defp outgoing_body(nil, _view), do: {:ok, <<>>, nil}

  defp outgoing_body(source, view) do
    case Location.read(source, view) do
      {:ok, text} when is_binary(text) ->
        {:ok, text, nil}

      {:ok, value} ->
        {:ok, Jason.encode!(value), "application/json"}

      :missing ->
        {:ok, <<>>, nil}

      {:error, reason} ->
        {:error, "invalid_source", "the #{Location.describe(source)} cannot be read: #{reason}"}
    end
  end

  defp outgoing_headers(headers, content_type, view) do
    resolved = Enum.map(headers, fn {name, value} -> {name, Template.resolve(value, view)} end)

    has_type? = Enum.any?(resolved, fn {name, _} -> String.downcase(name) == "content-type" end)

    if content_type && not has_type?,
      do: resolved ++ [{"content-type", content_type}],
      else: resolved
  end

  # The exchange this step runs for: the request's id in every phase.
  defp exchange_id(view) do
    case Map.get(view, :request) do
      %{id: id} when is_binary(id) -> id
      _ -> nil
    end
  end

  # A whole body takes the response as it came; a JSON path or a variable
  # takes JSON when the body is JSON.
  defp written_value(%{in: kind, path: nil}, response)
       when kind in [:request_body, :response_body],
       do: response.body

  defp written_value(_target, %{body: body}) do
    case JsonPath.decode(body) do
      {:ok, json} -> json
      {:error, _reason} -> body
    end
  end

  ## Attempts, statuses and redirects

  defp attempts(request, opts, deadline, attempt, calls) do
    {result, calls} = follow(request, opts, deadline, attempt, 0, calls)

    if attempt < opts.retry.max_attempts and retry?(result, opts.retry.on) do
      delay = delay_ms(opts.retry, attempt)

      if remaining(deadline) > delay do
        Process.sleep(delay)
        attempts(request, opts, deadline, attempt + 1, calls)
      else
        {result, calls}
      end
    else
      {result, calls}
    end
  end

  defp follow(request, opts, deadline, attempt, hops, calls) do
    started = System.monotonic_time(:millisecond)

    case remaining(deadline) do
      0 ->
        {{:error, "timeout", "the step's time ran out before the call", 504}, calls}

      left ->
        result = forward_call().request(Map.put(request, :timeout_ms, left), [])
        time_ms = System.monotonic_time(:millisecond) - started
        calls = [call_record(request, result, attempt, time_ms) | calls]

        case result do
          {:ok, response} -> settle(response, request, opts, deadline, attempt, hops, calls)
          {:error, type, message} -> {{:error, type, message, error_status(type)}, calls}
        end
    end
  end

  defp settle(%{status: status} = response, request, opts, deadline, attempt, hops, calls) do
    cond do
      success?(status, opts.success_statuses) ->
        {{:ok, response}, calls}

      status in @redirect_statuses and opts.follow_redirects ->
        redirect(response, request, opts, deadline, attempt, hops, calls)

      true ->
        {{:error, "http_status", "the call answered #{status}", status}, calls}
    end
  end

  defp redirect(response, request, opts, deadline, attempt, hops, calls) do
    with true <- hops < @max_redirects,
         {:ok, url} <- redirect_url(request.url, response.headers),
         true <- same_origin?(url, request.url) do
      follow(redirected(request, url, response.status), opts, deadline, attempt, hops + 1, calls)
    else
      false ->
        {{:error, "http_status",
          "the call redirected #{response.status} past #{@max_redirects} hops or to another origin",
          response.status}, calls}

      :error ->
        {{:error, "http_status", "the call answered #{response.status} without a usable Location",
          response.status}, calls}
    end
  end

  # The service writes `Location`: one that does not parse is no redirect.
  defp redirect_url(base, headers) do
    case Enum.find(headers, fn {name, _} -> String.downcase(name) == "location" end) do
      {_name, location} -> merge_location(base, location)
      nil -> :error
    end
  end

  defp merge_location(base, location) do
    case URI.new(location) do
      {:ok, _uri} ->
        {:ok, base |> URI.merge(location) |> URI.to_string()}

      {:error, part} ->
        Logger.warning(
          "[Request] unusable redirect Location #{inspect(location)} at #{inspect(part)}"
        )

        :error
    end
  rescue
    error in ArgumentError ->
      Logger.warning(
        "[Request] unusable redirect Location #{inspect(location)}: #{Exception.message(error)}"
      )

      :error
  end

  defp same_origin?(a, b) do
    {ua, ub} = {URI.parse(a), URI.parse(b)}
    ua.scheme == ub.scheme and ua.host == ub.host and ua.port == ub.port
  end

  # 303, and 301/302 after a POST, are re-sent as a GET without a body.
  defp redirected(request, url, status) do
    if status == 303 or (status in [301, 302] and request.method == "POST"),
      do: %{
        request
        | url: url,
          method: "GET",
          body: <<>>,
          headers: without_body_headers(request.headers)
      },
      else: %{request | url: url}
  end

  # A redirect re-sent without a body no longer describes one.
  defp without_body_headers(headers) do
    Enum.reject(headers, fn {name, _} ->
      String.downcase(name) in ["content-type", "content-encoding", "content-language"]
    end)
  end

  defp success?(status, ranges), do: Enum.any?(ranges, &(status in &1))

  defp retry?({:ok, _response}, _on), do: false

  defp retry?({:error, "http_status", _message, status}, on),
    do: (status in 500..599 and "5xx" in on) or (status in 400..499 and "4xx" in on)

  defp retry?({:error, type, _message, _status}, on), do: type in on

  defp delay_ms(%{delay_ms: delay, backoff: "none"}, _attempt), do: delay
  defp delay_ms(%{delay_ms: delay, backoff: "linear"}, attempt), do: delay * attempt

  defp delay_ms(%{delay_ms: delay, backoff: "exponential"}, attempt),
    do: delay * Integer.pow(2, attempt - 1)

  # The status On error reads from `error.status` for each type.
  defp error_status("blocked"), do: 403
  defp error_status("timeout"), do: 504
  defp error_status("unavailable"), do: 503
  defp error_status(type) when type in ["connection", "tls", "forward_pipeline_failed"], do: 502
  defp error_status(_type), do: nil

  defp call_record(request, result, attempt, time_ms) do
    {status, exchange_id} =
      case result do
        {:ok, response} -> {response.status, response.exchange_id}
        {:error, _type, _message} -> {nil, nil}
      end

    %{
      exchange_id: exchange_id,
      method: request.method,
      url: request.url,
      status: status,
      time_ms: time_ms,
      attempt: attempt
    }
  end

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  # The call is made through a seam so the plugin's tests need no forward
  # side (`config :reactive_proxy, :forward_call`).
  defp forward_call, do: Application.get_env(:reactive_proxy, :forward_call, ForwardCall)

  ## The editor and the reference

  @impl true
  def editor, do: ReactiveProxyWeb.PipelinesLive.Plugins.RequestEditor

  @impl true
  def describe(settings) when is_map(settings) do
    method = Map.get(settings, "method", "GET")
    url = Map.get(settings, "url") || "?"
    "Request: #{method} #{url}"
  end

  def describe(_settings), do: "Request"

  @impl true
  def settings_schema do
    [
      %{
        key: "method",
        type: :enum,
        required: false,
        values: @methods,
        description: "The call's method. Defaults to GET."
      },
      %{
        key: "url",
        type: :string,
        required: true,
        description:
          "The URL called, http:// or https://. Its scheme, host and port are fixed; the path and query may hold templates (`${var.name}`, `${path}`)."
      },
      %{
        key: "headers",
        type: :list,
        required: false,
        description:
          "Headers sent with the call; values may hold templates. The framing headers (Host, Content-Length, Connection, …) are the proxy's. The called service's credentials do not belong here: a forward-side pipeline matched on its host and the proxy user adds them.",
        item: %{
          fields: [
            %{key: "name", type: :string, required: true, description: "The header name."},
            %{
              key: "value",
              type: :string,
              required: false,
              description: "The value; empty when absent."
            }
          ]
        }
      },
      Location.schema_field(
        "source",
        "The body sent with the call. A value that is not text is sent as JSON. Without one the call has no body.",
        false
      ),
      Location.schema_field(
        "target",
        "Where the response body is written: a whole body as it came, a JSON path or a variable as JSON when the body is JSON.",
        true
      ),
      %{
        key: "proxy_user_id",
        type: :string,
        required: true,
        description:
          "The proxy user the call is made as: one of the tenant's, active, with \"Pipelines may act as this user\" granted. Forward-side pipelines matched on this user run on the call."
      },
      %{
        key: "success_statuses",
        type: :list,
        required: false,
        description:
          "The statuses that count as success: `2xx`, `201` or `200-204`. Defaults to `[\"2xx\"]`; any other status fails the step with `http_status`.",
        item: :string
      },
      %{
        key: "follow_redirects",
        type: :enum,
        required: false,
        values: ["true", "false"],
        description:
          "Whether a redirect is followed: at most #{@max_redirects}, to the same origin, each a call of its own. Off by default, and then a redirect is a status like any other."
      },
      %{
        key: "retry",
        type: :map,
        required: false,
        description:
          "Re-sends the call: `max_attempts` (1 to #{@max_attempts}), `delay_ms` (0 to #{@max_delay_ms}) between attempts, `backoff` (#{Enum.join(@backoffs, ", ")}) and `on`, the outcomes retried (#{Enum.join(@retry_on, ", ")}). Every attempt and delay counts against the step's timeout."
      }
    ]
  end
end
