defmodule AlterneraProxy.Plugin.Variables do
  @moduledoc """
  The template language of a step's settings: `${…}` placeholders and
  tenant variable references resolved against the data of an exchange, and
  the request facts they read. What only the running pipelines know comes
  through `Plugin.Host`.
  """

  require Logger

  alias AlterneraProxy.Plugin.Host
  alias AlterneraProxy.Plugin.Input
  alias AlterneraProxy.Plugin.JsonPath
  alias AlterneraProxy.Plugin.StepOutputs

  @doc """
  Generates a unique request ID with timestamp for tracking.
  """
  def generate_request_id do
    "req-#{System.unique_integer([:positive])}-#{System.system_time(:millisecond)}"
  end

  @doc """
  Resolves variable placeholders in strings with request data:
  `${client_ip}`, `${request_id}`, `${timestamp}`, `${method}` and
  `${path}`; `${client_cert.<field>}` and `${caller.<field>}`, a field of
  the verified client certificate or of the signed-in caller
  (`request_fact/2`); `${path.<name>}`, the value the pipeline's path template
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
  (`Plugin.JsonPath.dig/2`: text is read as JSON first, a plain map is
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
  scope `data[:pipeline_steps]` holds (`Plugin.StepOutputs`), with an
  optional key or JSON path after it
  (`${steps.langs.headers.etag}`, `${steps.part.body.value.0.No}`), read
  as a variable is; and `${input.<name>}`, an input of the call the
  pipeline runs in or a wrapper's inner parameter, from
  `data[:pipeline_input]` (`Pipelines.CallInputs`), with an optional path
  after it, read the same way, and `${context.<name>}`, a context value
  the pipeline sees (spec 063), from `data[:pipeline_context]`, likewise;
  these substituted last, so no other
  placeholder's value is read as one. A value without `${` or `{{` is returned as it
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
  resolve raises `Plugin.UnresolvedVariableError`.
  """
  def resolve(value, data) when is_binary(value) do
    if :binary.match(value, "{{") != :nomatch and Host.tenant_var_references?(value) do
      Host.resolve_tenant_vars!(
        value,
        data[:tenant_vars],
        [allow_secret?: Map.get(data, :allow_secret?, true)],
        &resolve_placeholders(&1, data)
      )
    else
      resolve_placeholders(value, data)
    end
  end

  def resolve(value, _data), do: value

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
    |> substitute_client_cert(data)
    |> substitute_caller(data)
    |> substitute_allowed_methods(data)
    |> substitute_path_params(data[:path_params])
    |> substitute_outputs_and_inputs(
      data[:pipeline_steps],
      data[:pipeline_input],
      data[:pipeline_context]
    )
  end

  @client_cert_field ~r/\$\{client_cert\.([a-z_]{1,32})\}/

  # `${client_cert.<field>}`: a field of the verified client certificate a
  # reverse site asked for (`request_fact(:client_cert, …)`); nothing
  # without one, or for a field it does not have. `sans` reads as its
  # names joined with a comma.
  defp substitute_client_cert(value, data) do
    if String.contains?(value, "${client_cert.") do
      cert = request_fact(:client_cert, data) || %{}

      Regex.replace(@client_cert_field, value, fn _whole, field ->
        case Enum.find(cert, fn {key, _} -> to_string(key) == field end) do
          {_key, names} when is_list(names) -> Enum.join(names, ",")
          {_key, nil} -> ""
          {_key, text} -> to_string(text)
          nil -> ""
        end
      end)
    else
      value
    end
  end

  @caller_field ~r/\$\{caller\.([a-z_]{1,32})\}/

  # `${caller.<field>}`: a field of the signed-in caller
  # (`request_fact(:caller, …)`); nothing for an anonymous caller, nor for a
  # field it does not have. `groups` and `scopes` read as their names
  # joined with a comma, as a certificate's `sans` do.
  defp substitute_caller(value, data) do
    if String.contains?(value, "${caller.") do
      caller = request_fact(:caller, data) || %{}

      Regex.replace(@caller_field, value, fn _whole, field ->
        case Map.get(caller, field) do
          names when is_list(names) -> Enum.join(names, ",")
          nil -> ""
          text -> text
        end
      end)
    else
      value
    end
  end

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
      String.replace(value, "${allowed_methods}", Host.allowed_methods(data))
    else
      value
    end
  end

  @step_output StepOutputs.template()

  # `${input.<name>}` and `${context.<name>}` (spec 063), with an optional path.
  @input ~r/\$\{(input|context)\.([A-Za-z_][A-Za-z0-9_]{0,63})(?:\.([^}]*))?\}/

  # An earlier step's output (`Plugin.StepOutputs`) and an input of the
  # call the pipeline runs in or an inner parameter
  # (`Pipelines.CallInputs`), read as a variable is: a string as it is,
  # any other value as JSON, nothing when missing. All in one pass, so no
  # value is read as another's template.
  defp substitute_outputs_and_inputs(value, steps, inputs, context) do
    steps? = String.contains?(value, "${steps.")
    late? = String.contains?(value, "${input.") or String.contains?(value, "${context.")

    case {steps?, late?} do
      {false, false} ->
        value

      {true, false} ->
        substitute_step_outputs(value, steps)

      {false, true} ->
        substitute_inputs(value, inputs, context)

      {true, true} ->
        # Split on the inputs and substitute the steps in the text
        # between. The parts alternate: text, a placeholder, …
        Regex.split(@input, value, include_captures: true)
        |> Enum.with_index()
        |> Enum.map_join(fn
          {placeholder, index} when rem(index, 2) == 1 ->
            substitute_inputs(placeholder, inputs, context)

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

  defp substitute_inputs(value, inputs, context) do
    Regex.replace(@input, value, fn _whole, namespace, name, rest ->
      source = if namespace == "context", do: context, else: inputs
      Input.fetch(source, name, JsonPath.segments(rest)) |> as_text()
    end)
  end

  defp as_text({:ok, nil}), do: ""
  defp as_text({:ok, text}) when is_binary(text), do: text
  defp as_text({:ok, other}), do: Jason.encode!(other)
  defp as_text(:error), do: ""

  @request_facts [:path, :method, :request_id, :timestamp, :client_ip, :client_cert, :caller]

  @typedoc "A request fact `request_fact/2` reads."
  @type request_fact ::
          :path | :method | :request_id | :timestamp | :client_ip | :client_cert | :caller

  @doc "The request facts, in the order a script's `req` lists them (`Plugins.Script`)."
  @spec request_facts() :: [request_fact()]
  def request_facts, do: @request_facts

  @doc """
  The request facts `${client_ip}`, `${request_id}`, `${timestamp}`,
  `${method}` and `${path}` resolve to, read from `request` (a request
  map, or the data `resolve/2` gets): a Script's `req` reads the
  same (`Plugins.Script`). `:path` is the request's `path`, without the
  query, as the exchange holds it at that point (after an earlier
  Rewrite of it); `:timestamp` the current Unix time in seconds, an
  integer. A request without one reads `"unknown"`, a new
  `generate_request_id/0`, `"GET"` or `"/"`. `:client_cert` is the
  verified client certificate's identity a reverse site asked for, a map
  of `subject`, `issuer`, `common_name`, `sans`, `serial`, `fingerprint`
  and `not_after`, or `nil` without one. `:caller` is the caller the
  request signed in as, read from its `auth_info`, or `nil` for an
  anonymous one: a map of `id` (the proxy user), `name`, `method` (how it
  signed in: `api_key`, `jwt`, `client_certificate`, or the forward door's
  method), `subject` and `issuer` (the token's, for a token caller), and
  `groups` and `scopes` (lists), each left out when the caller has none,
  and `key`, the caller's `caller_key/2`. A caller has signed in when it is a proxy user, at either door, or a
  token caller mapped to none, as for a pipeline's access block
  (`Pipelines.Access`).
  """
  @spec request_fact(request_fact(), map() | nil) ::
          String.t() | integer() | map() | nil
  def request_fact(:timestamp, _request), do: System.system_time(:second)
  def request_fact(:client_ip, request), do: fact(request, :client_ip) || "unknown"
  def request_fact(:request_id, request), do: fact(request, :request_id) || generate_request_id()
  def request_fact(:method, request), do: fact(request, :method) || "GET"
  def request_fact(:path, request), do: fact(request, :path) || "/"
  def request_fact(:client_cert, request), do: fact(request, :client_cert)
  def request_fact(:caller, request), do: caller(fact(request, :auth_info))

  defp fact(request, key) when is_map(request), do: Map.get(request, key)
  defp fact(nil, _key), do: nil

  defp caller(%{} = auth_info) do
    proxy_user_id = text(Map.get(auth_info, :proxy_user_id))
    subject = if Map.get(auth_info, :method) == :jwt, do: text(Map.get(auth_info, :subject))

    if proxy_user_id || subject do
      %{
        "id" => proxy_user_id,
        "name" => text(Map.get(auth_info, :display_name)),
        "method" => text(Map.get(auth_info, :method)),
        "subject" => subject,
        "issuer" => subject && text(Map.get(auth_info, :token_iss)),
        "groups" => names(Map.get(auth_info, :groups)),
        "scopes" => names(Map.get(auth_info, :scopes)),
        "key" => caller_key(auth_info, nil)
      }
      |> Map.reject(fn {_key, value} -> value == nil end)
    end
  end

  defp caller(_auth_info), do: nil

  # A mapped subject is at most 500 characters; an unmapped one is the
  # issuer's, unchecked, so a longer one is keyed by its digest.
  @subject_key_cap 500

  @doc """
  The key that names one caller, for what is counted per caller (a usage
  plan) and for `${caller.key}`: `user:<proxy_user_id>` for a proxy user,
  whichever credential it signed in with; `subject:<trusted_issuer_id>:<subject>`
  for a token caller mapped to no proxy user, a subject over
  #{@subject_key_cap} bytes replaced by `sha256:<hex>` of it; otherwise
  `address:<client_ip>`, from `client_ip` (text or an address tuple), or
  `nil` without one. An internal replay (`method: "internal"`) has no key.
  """
  @spec caller_key(map() | nil, String.t() | tuple() | nil) :: String.t() | nil
  def caller_key(%{method: "internal"}, _client_ip), do: nil

  def caller_key(%{proxy_user_id: id}, _client_ip) when is_binary(id) and id != "",
    do: "user:" <> id

  def caller_key(%{method: :jwt, trusted_issuer_id: issuer_id, subject: subject}, _client_ip)
      when is_binary(issuer_id) and is_binary(subject) and subject != "",
      do: "subject:" <> issuer_id <> ":" <> subject_key(subject)

  def caller_key(_auth_info, client_ip), do: address_key(client_ip)

  defp subject_key(subject) when byte_size(subject) <= @subject_key_cap, do: subject

  defp subject_key(subject),
    do: "sha256:" <> Base.encode16(:crypto.hash(:sha256, subject), case: :lower)

  defp address_key(ip) when is_binary(ip) and ip != "", do: "address:" <> ip

  defp address_key(ip) when is_tuple(ip) do
    case :inet.ntoa(ip) do
      {:error, :einval} -> nil
      text -> "address:" <> List.to_string(text)
    end
  end

  defp address_key(_ip), do: nil

  defp text(value) when is_binary(value) and value != "", do: value

  defp text(value) when is_atom(value) and value not in [nil, true, false],
    do: Atom.to_string(value)

  defp text(_value), do: nil

  defp names([_ | _] = list), do: Enum.filter(list, &is_binary/1)
  defp names(_value), do: nil

  # A variable's name, then an optional path after a dot (a name holds no
  # dot, so the first dot starts the path).
  @exchange_variable ~r/\$\{var\.([A-Za-z_][A-Za-z0-9_]{0,63})(?:\.([^}]*))?\}/
  @error_field ~r/\$\{error\.(type|message|step_id|status|target|attempt)\}/
  @error_output ~r/\$\{error\.outputs\.([A-Za-z0-9_][A-Za-z0-9_.-]{0,319})\}/
  @error_detail ~r/\$\{error\.(step|request|response|cause|answer)(?:\.([^}]*))?\}/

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
