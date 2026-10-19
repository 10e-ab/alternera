defmodule ReactiveProxy.Proxy.HttpUtils do
  @moduledoc """
  Shared HTTP utility functions for URL building, query parsing, and request handling.
  Consolidates duplicate code patterns across the pipelines system.
  """

  require Logger

  alias ReactiveProxy.Pipelines.AllowedMethods
  alias ReactiveProxy.Pipelines.CallInputs
  alias ReactiveProxy.Pipelines.StepOutputs
  alias ReactiveProxy.Pipelines.TenantVars
  alias ReactiveProxy.Plugins.JsonPath
  alias ReactiveProxy.Plugins.Location

  @doc """
  Builds a URL from request components with consistent formatting.
  """
  def build_url(request) when is_map(request) do
    scheme = request[:scheme] || "http"
    host = get_host_from_request(request)
    port = extract_port_from_request(request)
    path = request[:path] || "/"
    query = request[:query_string]

    host_with_port = format_host_with_port(scheme, host, port)
    url = "#{scheme}://#{host_with_port}#{path}"
    append_query(url, query)
  end

  defp format_host_with_port("https", host, 443), do: host
  defp format_host_with_port("http", host, 80), do: host
  defp format_host_with_port(_scheme, host, nil), do: host
  defp format_host_with_port(_scheme, host, port), do: "#{host}:#{port}"

  defp append_query(url, nil), do: url
  defp append_query(url, ""), do: url
  defp append_query(url, query), do: "#{url}?#{query}"

  @doc """
  Extracts host from various request formats with consistent priority.
  Returns only the hostname part, without port.
  """
  def get_host_from_request(request) do
    host_with_port =
      cond do
        # Try explicit :host field first
        host = request[:host] -> host
        # Try headers - handle both map and list formats
        host = get_host_header(request[:headers]) -> host
        # Try extracting from URL
        url = request[:url] -> extract_host_from_url(url)
        true -> "unknown"
      end

    # Strip port if present (e.g., "example.com:8080" -> "example.com")
    case parse_host_port(host_with_port) do
      {hostname, _port} when is_binary(hostname) -> hostname
      _ -> host_with_port
    end
  end

  @doc """
  Whether `get_host_from_request/1` gives the same answer for `request` as
  for `previous` because every input it reads is the same: the `:host`
  field when it is set, otherwise also the headers (the Host header) and
  the `:url`. A compiled pipelines module (`Pipelines.Compiler`) keeps the
  host it derived for the previous cascade pass when this holds. Any input
  `get_host_from_request/1` comes to read must be compared here too.
  """
  @spec host_inputs_equal?(map(), map()) :: boolean()
  def host_inputs_equal?(request, previous) do
    host = request[:host]

    host === previous[:host] and
      (host not in [nil, false] or
         (request[:headers] === previous[:headers] and request[:url] === previous[:url]))
  end

  # Extract Host header from headers, handling both map and list formats
  defp get_host_header(headers) when is_map(headers) do
    headers["Host"] || headers["host"]
  end

  defp get_host_header(headers) when is_list(headers) do
    Enum.find_value(headers, fn
      {key, value} when is_binary(key) ->
        if String.downcase(key) == "host", do: value

      _ ->
        nil
    end)
  end

  defp get_host_header(_), do: nil

  @doc """
  Extracts host from URL string, handling ports appropriately.
  """
  def extract_host_from_url(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: host} when not is_nil(host) ->
        # Return only the hostname without port
        # Port is handled separately in the request map
        host

      _ ->
        "unknown"
    end
  end

  def extract_host_from_url(_), do: "unknown"

  @doc """
  Parses query string into a map with consistent URL decoding.
  """
  def parse_query_string(""), do: %{}

  def parse_query_string(query_string) when is_binary(query_string) do
    query_string
    |> String.split("&", trim: true)
    |> Enum.reduce(%{}, fn param, acc ->
      case String.split(param, "=", parts: 2) do
        ["", _value] ->
          acc

        [key, value] ->
          Map.put(acc, URI.decode_www_form(key), URI.decode_www_form(value))

        [key] ->
          Map.put(acc, URI.decode_www_form(key), "")

        _ ->
          acc
      end
    end)
  end

  def parse_query_string(_), do: %{}

  @doc """
  Builds query string from parameter map.
  """
  def build_query_string(params) when params == %{}, do: ""

  def build_query_string(params) when is_map(params) do
    Enum.map_join(params, "&", fn {k, v} ->
      "#{URI.encode_www_form(k)}=#{URI.encode_www_form(v)}"
    end)
  end

  @doc """
  Normalizes headers to lowercase keys for consistent comparison.
  """
  def normalize_headers(headers) when is_map(headers) do
    headers
    |> Enum.map(fn {k, v} -> {String.downcase(to_string(k)), v} end)
    |> Map.new()
  end

  def normalize_headers(headers) when is_list(headers) do
    headers
    |> Enum.map(fn {k, v} -> {String.downcase(to_string(k)), v} end)
    |> Map.new()
  end

  def normalize_headers(_), do: %{}

  @doc """
  Parses a `host`, `host:port`, `[v6]` or `[v6]:port` string into
  `{host, port}`, with `nil` for a port that is absent.

  An IPv6 literal comes back without its brackets, the form the forwarder
  holds a host in and a dial needs. A bare IPv6 literal is a host with no
  port. A string this cannot take apart (a port that is not a number, a
  bracket that is not closed) comes back whole as the host. Every colon used
  to be a separator, so an IPv6 literal matched no clause and raised.
  """
  @spec parse_host_port(term()) :: {String.t() | nil, non_neg_integer() | nil}
  def parse_host_port("[" <> rest = host_string) do
    case :binary.split(rest, "]") do
      [address, ""] -> {address, nil}
      [address, ":" <> port_str] -> with_port(address, port_str, host_string)
      _ -> {host_string, nil}
    end
  end

  def parse_host_port(host_string) when is_binary(host_string) do
    case :binary.split(host_string, ":", [:global]) do
      [host] -> {host, nil}
      [host, port_str] -> with_port(host, port_str, host_string)
      # More than one colon and no brackets: a bare IPv6 literal, no port.
      _ -> {host_string, nil}
    end
  end

  def parse_host_port(_), do: {nil, nil}

  defp with_port(host, port_str, host_string) do
    case Integer.parse(port_str) do
      {port, ""} -> {host, port}
      _ -> {host_string, nil}
    end
  end

  @doc """
  Extracts port from request with fallback hierarchy.
  Returns default port based on scheme if no port is explicitly provided.
  """
  def extract_port_from_request(request) do
    request[:port] ||
      extract_port_from_headers(request) ||
      extract_port_from_url(request[:url]) ||
      default_port_for_scheme(request[:scheme])
  end

  @doc """
  Whether `request[:port] || extract_port_from_request(request)` gives the
  same answer for `request` as for `previous`: the `:port` field when it is
  set, otherwise also the headers, the `:url` and the `:scheme`. The
  counterpart of `host_inputs_equal?/2` for the port.
  """
  @spec port_inputs_equal?(map(), map()) :: boolean()
  def port_inputs_equal?(request, previous) do
    port = request[:port]

    port === previous[:port] and
      (port not in [nil, false] or
         (request[:headers] === previous[:headers] and request[:url] === previous[:url] and
            request[:scheme] === previous[:scheme]))
  end

  defp extract_port_from_headers(request) do
    host_header = request[:headers]["Host"] || request[:headers]["host"]

    if host_header do
      extract_port_from_host(host_header) || default_port_for_scheme(request[:scheme])
    else
      nil
    end
  end

  defp extract_port_from_url(nil), do: nil

  defp extract_port_from_url(url) do
    case URI.parse(url) do
      %URI{port: port} when is_integer(port) -> port
      %URI{scheme: scheme} -> default_port_for_scheme(scheme)
    end
  end

  defp default_port_for_scheme("https"), do: 443
  defp default_port_for_scheme("http"), do: 80
  defp default_port_for_scheme(_), do: nil

  @doc """
  Extracts port from host string (e.g., "example.com:8080" -> 8080).
  """
  def extract_port_from_host(host) when is_binary(host) do
    case String.split(host, ":") do
      [_hostname, port] ->
        case Integer.parse(port) do
          {port_num, ""} -> port_num
          _ -> nil
        end

      _ ->
        nil
    end
  end

  def extract_port_from_host(_), do: nil

  @doc """
  Generates a unique request ID with timestamp for tracking.
  """
  def generate_request_id do
    "req-#{System.unique_integer([:positive])}-#{System.system_time(:millisecond)}"
  end

  @doc """
  Resolves variable placeholders in strings with request data:
  `${client_ip}`, `${request_id}`, `${timestamp}`, `${method}` and
  `${path}`; `${path.<name>}`, the value the pipeline's path template
  matched for `{name}` (`data[:path_params]`, `Pipelines.PathParams`),
  percent-decoded, nothing for a name it did not match;
  `${allowed_methods}`, the methods of the pipelines that
  match the request but for their method condition, as an `Allow` header
  lists them (`"GET, POST"`, empty when none;
  `Pipelines.AllowedMethods`), computed only for a value that names it;
  `${var.<name>}`, the exchange variable `name` from
  `data[:pipeline_vars]` (`Pipelines.Runner`): a string as it is, any
  other JSON value as JSON text, nothing for a variable no step set;
  `${var.<name>.<path>}`, the value at a JSON path inside it
  (`Plugins.JsonPath.dig/2`: text is read as JSON first, a plain map is
  walked by key), read the same way and nothing when the path leads
  nowhere; and
  `${error.<name>}` (`type`, `message`, `step_id`, `status`, `attempt`),
  the error a catch or On error handles, from `data[:pipeline_error]`:
  nothing outside one; `${error.outputs.<name>}`, a value the failed
  step's To rows selected (`Runner.Error`'s `outputs`, by the variable a
  row writes, else its output, `headers.etag`), as a variable is read;
  `${error.step}`, `${error.request}` and `${error.response}`, the failed
  step and its call (`Runner.Error`), and `${error.cause}`, the error an
  On error was handling when it failed itself, each with an optional path
  inside it
  (`${error.response.body.error.message}`), read as a variable with a
  path is; and `${steps.<id>.<output>}`, an earlier step's output in the
  scope `data[:pipeline_steps]` holds (`Pipelines.StepOutputs`), with an
  optional key or JSON path after it
  (`${steps.langs.headers.etag}`, `${steps.part.body.value.0.No}`), read
  as a variable is; and `${input.<name>}`, an input of the call the
  pipeline runs in, from `data[:pipeline_input]` (`Pipelines.CallInputs`),
  and `${provided.<name>}`, a value the pipelines inside a wrapper
  provided (held in `data[:pipeline_vars]`, `Plugins.Location`), each
  with an optional path after it, read the same way; these
  substituted last, so no other placeholder's value is
  read as one. A value without `${` or `{{` is returned as it
  came: most rewritten header values are literals, and the replacement
  passes cost more than the rest of a header rewrite together.

  `{{NAME}}` and `{{secret.NAME}}` are tenant variables
  (`Pipelines.TenantVars`), checked against `data[:tenant_vars]`: a plain
  one resolves to its value, a secret one to the reference stamped with
  the exchange's token (the value is put in where the request leaves the
  proxy, `Pipelines.WireSecrets`);
  `data[:allow_secret?]` false refuses a secret reference. The `${…}`
  placeholders apply to the text around the references only, so a
  variable's value is never read as a template. A reference that does not
  resolve raises `Pipelines.UnresolvedVariableError`.
  """
  def resolve_variables(value, data) when is_binary(value) do
    if :binary.match(value, "{{") != :nomatch and TenantVars.references?(value) do
      TenantVars.resolve!(
        value,
        data[:tenant_vars],
        [allow_secret?: Map.get(data, :allow_secret?, true)],
        &resolve_placeholders(&1, data)
      )
    else
      resolve_placeholders(value, data)
    end
  end

  def resolve_variables(value, _data), do: value

  defp resolve_placeholders(value, data) do
    case :binary.match(value, "${") do
      :nomatch -> value
      _found -> substitute_variables(value, data)
    end
  end

  defp substitute_variables(value, data) do
    value
    |> substitute_exchange_variables(data[:pipeline_vars])
    |> substitute_error_fields(data[:pipeline_error])
    |> String.replace("${client_ip}", fn _ -> request_fact(:client_ip, data) end)
    |> String.replace("${request_id}", fn _ -> request_fact(:request_id, data) end)
    |> String.replace("${timestamp}", fn _ -> to_string(request_fact(:timestamp, data)) end)
    |> String.replace("${method}", fn _ -> request_fact(:method, data) end)
    |> String.replace("${path}", fn _ -> request_fact(:path, data) end)
    |> substitute_allowed_methods(data)
    |> substitute_path_params(data[:path_params])
    |> substitute_outputs_and_inputs(
      data[:pipeline_steps],
      data[:pipeline_input],
      provided(data[:pipeline_vars])
    )
  end

  # The values the pipelines inside provided (`Plugins.Location`'s
  # `:provided`), held in the variables under a key no variable name is.
  defp provided(%{} = vars), do: Map.get(vars, Location.provided_key())
  defp provided(_vars), do: nil

  @path_param ~r/\$\{path\.([A-Za-z_][A-Za-z0-9_]{0,63})\}/

  # `${path.<name>}`: a value the pipeline's path template matched
  # (`Pipelines.PathParams`, the request's `:path_params`), decoded;
  # nothing for a name it did not match, as for a variable no step set.
  defp substitute_path_params(value, params) do
    if String.contains?(value, "${path.") do
      Regex.replace(@path_param, value, fn _whole, name ->
        Map.get(params || %{}, name) || ""
      end)
    else
      value
    end
  end

  # Computed only for a template that names it, and once however often it
  # does: the scan matches the tenant's pipelines again.
  defp substitute_allowed_methods(value, data) do
    if String.contains?(value, "${allowed_methods}") do
      methods = data |> AllowedMethods.for_request() |> AllowedMethods.header_value()
      String.replace(value, "${allowed_methods}", methods)
    else
      value
    end
  end

  @step_output StepOutputs.template()

  # `${input.<name>}` and `${provided.<name>}`, each with an optional path.
  @input_or_provided ~r/\$\{(input|provided)\.([A-Za-z_][A-Za-z0-9_]{0,63})(?:\.([^}]*))?\}/

  # An earlier step's output (`Pipelines.StepOutputs`), an input of the
  # call the pipeline runs in (`Pipelines.CallInputs`) and a value the
  # pipelines inside provided, read as a variable is: a string as it is,
  # any other value as JSON, nothing when missing. All in one pass, so no
  # value is read as another's template.
  defp substitute_outputs_and_inputs(value, steps, inputs, provided) do
    steps? = String.contains?(value, "${steps.")

    late? =
      String.contains?(value, "${input.") or String.contains?(value, "${provided.")

    case {steps?, late?} do
      {false, false} ->
        value

      {true, false} ->
        substitute_step_outputs(value, steps)

      {false, true} ->
        substitute_inputs(value, inputs, provided)

      {true, true} ->
        # Split on the inputs and provided values and substitute the steps
        # in the text between. The parts alternate: text, a placeholder, …
        Regex.split(@input_or_provided, value, include_captures: true)
        |> Enum.with_index()
        |> Enum.map_join(fn
          {placeholder, index} when rem(index, 2) == 1 ->
            substitute_inputs(placeholder, inputs, provided)

          {text, _index} ->
            substitute_step_outputs(text, steps)
        end)
    end
  end

  defp substitute_step_outputs(value, steps) do
    Regex.replace(@step_output, value, fn _whole, id, output, rest ->
      StepOutputs.fetch(steps, {id, output}, JsonPath.segments(rest)) |> as_text()
    end)
  end

  defp substitute_inputs(value, inputs, provided) do
    Regex.replace(@input_or_provided, value, fn
      _whole, "input", name, rest ->
        CallInputs.fetch(inputs, name, JsonPath.segments(rest)) |> as_text()

      _whole, "provided", name, rest ->
        CallInputs.fetch(provided, name, JsonPath.segments(rest)) |> as_text()
    end)
  end

  defp as_text({:ok, nil}), do: ""
  defp as_text({:ok, text}) when is_binary(text), do: text
  defp as_text({:ok, other}), do: Jason.encode!(other)
  defp as_text(:error), do: ""

  @request_facts [:path, :method, :request_id, :timestamp, :client_ip]

  @typedoc "A request fact `request_fact/2` reads."
  @type request_fact :: :path | :method | :request_id | :timestamp | :client_ip

  @doc "The request facts, in the order a script's `req` lists them (`Plugins.Script`)."
  @spec request_facts() :: [request_fact()]
  def request_facts, do: @request_facts

  @doc """
  The request facts `${client_ip}`, `${request_id}`, `${timestamp}`,
  `${method}` and `${path}` resolve to, read from `request` (a request
  map, or the data `resolve_variables/2` gets): a Script's `req` reads the
  same (`Plugins.Script`). `:path` is the request's `path`, without the
  query, as the exchange holds it at that point (after an earlier
  Rewrite of it); `:timestamp` the current Unix time in seconds, an
  integer. A request without one reads `"unknown"`, a new
  `generate_request_id/0`, `"GET"` or `"/"`.
  """
  @spec request_fact(request_fact(), map() | nil) ::
          String.t() | integer()
  def request_fact(:timestamp, _request), do: System.system_time(:second)
  def request_fact(:client_ip, request), do: fact(request, :client_ip) || "unknown"
  def request_fact(:request_id, request), do: fact(request, :request_id) || generate_request_id()
  def request_fact(:method, request), do: fact(request, :method) || "GET"
  def request_fact(:path, request), do: fact(request, :path) || "/"

  defp fact(request, key) when is_map(request), do: Map.get(request, key)
  defp fact(nil, _key), do: nil

  # A variable's name, then an optional path after a dot (a name holds no
  # dot, so the first dot starts the path).
  @exchange_variable ~r/\$\{var\.([A-Za-z_][A-Za-z0-9_]{0,63})(?:\.([^}]*))?\}/
  @error_field ~r/\$\{error\.(type|message|step_id|status|attempt)\}/
  @error_output ~r/\$\{error\.outputs\.([A-Za-z0-9_][A-Za-z0-9_.-]{0,319})\}/
  @error_detail ~r/\$\{error\.(step|request|response|cause)(?:\.([^}]*))?\}/

  defp substitute_error_fields(value, error) do
    if String.contains?(value, "${error.") do
      fields = error_fields(error)

      value
      |> substitute_error_field(fields)
      |> substitute_error_output(Map.get(fields, "outputs"))
      |> substitute_error_detail(fields)
    else
      value
    end
  end

  defp substitute_error_field(value, fields) do
    Regex.replace(@error_field, value, fn _whole, name ->
      case Map.get(fields, name) do
        nil -> ""
        text -> to_string(text)
      end
    end)
  end

  # A selected value reads as a variable does: a string as it is, any
  # other JSON value as JSON text, nothing when absent.
  defp substitute_error_output(value, outputs) do
    Regex.replace(@error_output, value, fn _whole, name ->
      case if(is_map(outputs), do: Map.get(outputs, name)) do
        nil -> ""
        text when is_binary(text) -> text
        other -> Jason.encode!(other)
      end
    end)
  end

  # The failed step and its call, whole or at a path inside, read as a
  # variable with a path is.
  defp substitute_error_detail(value, fields) do
    Regex.replace(@error_detail, value, fn _whole, name, path ->
      case exchange_variable(fields, name, path) do
        nil -> ""
        text when is_binary(text) -> text
        other -> error_detail_json(other)
      end
    end)
  end

  # Resolved while a failure is answered, so it never raises: a term JSON
  # cannot encode reads as its inspection.
  defp error_detail_json(value) do
    case Jason.encode(value) do
      {:ok, json} ->
        json

      {:error, reason} ->
        Logger.warning("An ${error.…} value could not be encoded as JSON: #{inspect(reason)}")
        inspect(value)
    end
  end

  defp error_fields(%{__struct__: _} = error), do: error |> Map.from_struct() |> error_fields()

  # The cause (the error an On error was handling when it failed) reads as
  # the error does, one level deep.
  defp error_fields(%{} = error) do
    Map.new(error, fn
      {key, %{__struct__: _} = cause} when key in [:cause, "cause"] ->
        {"cause", cause |> Map.from_struct() |> Map.delete(:cause) |> error_fields()}

      {key, value} ->
        {to_string(key), value}
    end)
  end

  defp error_fields(_none), do: %{}

  defp exchange_variable(vars, name, ""), do: Map.get(vars || %{}, name)

  defp exchange_variable(vars, name, path) do
    with {:ok, value} <- Map.fetch(vars || %{}, name),
         {:ok, found} <- JsonPath.dig(value, JsonPath.segments(path)) do
      found
    else
      :error -> nil
    end
  end

  defp substitute_exchange_variables(value, vars) do
    if String.contains?(value, "${var.") do
      Regex.replace(@exchange_variable, value, fn _whole, name, path ->
        case exchange_variable(vars, name, path) do
          nil -> ""
          text when is_binary(text) -> text
          other -> Jason.encode!(other)
        end
      end)
    else
      value
    end
  end
end
