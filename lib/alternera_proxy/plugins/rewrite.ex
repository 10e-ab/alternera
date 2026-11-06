defmodule AlterneraProxy.Plugins.Rewrite do
  @moduledoc """
  Changes the head of the request before it is forwarded, or of the
  response before it is returned. Settings (`Plugins.Transform.Settings`):

      %{"direction" => "request", "rewrites" => [%{"type" => "headers", "set" => %{"X-Env" => "staging"}}]}

  On the request a step takes the types `Transform.Head` applies:
  `protocol`, `rewrite_host`, `rewrite_url`, `headers`, `path`, `rewrite`
  and `query`. On the response it takes `headers` only: a
  response has no host, path or query of its own. A body action
  belongs in a Transform step (`Plugins.Transform`).

  The step runs in one phase, `request/3` or `response/3` by its
  direction. A response step with no rewrites asks for none, so
  the forwarder passes the response through as it came.

  `init/1` also checks the two things a rewrite writes into a
  message head as they stand: header names, which must be field names
  (RFC 9110 §5.1 tokens), and a rewritten path, which may carry neither a
  space nor a control character. Either would change where a line of the
  head ends or what it means to the upstream that reads it. A
  `rewrite_url` target must be an absolute `http` or `https` URL with a
  host, for the same reason. A `protocol` rewrite's `target_protocol` and
  a `path` rewrite's `action` must be values `Transform.Head` applies
  (`Head.protocols/0`, `Head.path_actions/0`): any other would do
  nothing. A write
  with such a rewrite is refused. A step stored before a check existed is
  loaded leniently (`load/1`): the rewrites it would refuse are skipped,
  logged and recorded on the step's outcome, and the others apply; a step
  with no usable rewrite is unavailable. `H1PoolForwarder` applies the same
  two checks when it rebuilds a request.
  """

  use AlterneraProxy.Plugin,
    id: "rewrite",
    directional: true,
    name: "Rewrite",
    description:
      "Changes the head of the request before it is forwarded, or of the response before it is returned: headers, and on the request path, query, host and protocol.",
    feature: nil

  alias AlterneraProxy.Plugins.Transform.Head
  alias AlterneraProxy.Plugins.Transform.Settings
  alias AlterneraProxy.Plugins.Transform.Transformation
  alias AlterneraProxy.Proxy.Streaming.H1Grammar

  @shape %{name: "Rewrite", key: :rewrites, noun: "rewrite"}

  @request_types ~w(protocol rewrite_host rewrite_url headers path rewrite query)
  @response_types ~w(headers)

  @doc "The rewrite types a step takes on `direction`."
  @spec types(String.t()) :: [String.t()]
  def types("request"), do: @request_types
  def types("response"), do: @response_types

  # The prepared settings keep the rewrites as stored, for the step's
  # summary, and add them prepared for `Transform.Head` under `:prepared`
  # (`Head.prepare/1`), so a request does not look each field up again.
  @impl true
  def init(settings) do
    with {:ok, opts} <- Settings.init(settings, @shape, &problem/2) do
      {:ok, Map.put(opts, :prepared, Head.prepare(opts.rewrites))}
    end
  end

  # A stored step: the rewrites `init/1` would refuse are skipped and named,
  # the others prepared as `init/1` prepares them.
  @impl true
  def load(settings) do
    with {:ok, opts, skipped} <- Settings.load(settings, @shape, &problem/2) do
      {:ok, Map.put(opts, :prepared, Head.prepare(opts.rewrites)), skipped}
    end
  end

  @impl true
  def requirements(%{direction: :request}), do: [:request]
  def requirements(%{direction: :response, rewrites: [_ | _]}), do: [:response]
  def requirements(_opts), do: []

  @impl true
  def request(request, %{rewrites: rewrites} = opts, context) do
    transformed =
      case {Map.get(context, :error), Map.get(context, :tenant_vars), view_context(context)} do
        {nil, nil, nil} ->
          Head.apply_request(request, prepared(opts))

        {error, tenant_vars, pipeline_context} ->
          request
          |> Map.put(:pipeline_error, error)
          |> Map.put(:tenant_vars, tenant_vars)
          |> Map.put(:pipeline_context, pipeline_context)
          |> Head.apply_request(prepared(opts))
          |> Map.drop([:pipeline_error, :tenant_vars, :pipeline_context])
      end

    {:cont, transformed, %{summary: %{rewrites: rewrites}}}
  end

  # A value may name an exchange variable (`${var.<name>}`), a request
  # fact (`${path}`, `${method}`, `${request_id}`, `${client_ip}`,
  # `${client_cert.<field>}`, `${caller.<field>}`) or a
  # path value (`${path.<name>}`), or the context the pipeline sees
  # (`${context.<name>}`, spec 063). On the
  # request both ride on the request itself; on the response they come
  # from the exchange view, the request as forwarded, which the step asks
  # for only then. In a catch or On error, `${error.<name>}` names the
  # error it handles (the context's `:error`).
  @impl true
  def response(response, %{rewrites: rewrites} = opts, context) do
    view = Map.get(context, :view) || %{}

    transformed =
      Head.apply_response(
        response,
        prepared(opts),
        Map.get(view, :vars, %{}),
        Map.get(context, :error),
        Map.get(context, :tenant_vars),
        with_context(Map.get(view, :request), view_context(context))
      )

    {:cont, transformed, %{summary: %{rewrites: rewrites}}}
  end

  @impl true
  def exchange?(%{direction: :response, rewrites: rewrites}), do: names_variable?(rewrites)
  def exchange?(%{rewrites: rewrites}), do: names_context?(rewrites)
  def exchange?(_opts), do: false

  # The context the step's pipeline sees (spec 063), on the view a step
  # gets when it names `${context.` (`exchange?/1`); nil without one.
  defp view_context(context) do
    case Map.get(context, :view) do
      %{context: %{} = pipeline_context} when map_size(pipeline_context) > 0 -> pipeline_context
      _none -> nil
    end
  end

  defp with_context(request, nil), do: request
  defp with_context(nil, pipeline_context), do: %{pipeline_context: pipeline_context}

  defp with_context(request, pipeline_context),
    do: Map.put(request, :pipeline_context, pipeline_context)

  defp names_context?(text) when is_binary(text), do: String.contains?(text, "${context.")
  defp names_context?(list) when is_list(list), do: Enum.any?(list, &names_context?/1)
  defp names_context?(map) when is_map(map), do: map |> Map.values() |> names_context?()
  defp names_context?(_other), do: false

  @exchange_names [
    "${var.",
    "${context.",
    "${path}",
    "${path.",
    "${method}",
    "${request_id}",
    "${client_ip}",
    "${client_cert.",
    "${caller."
  ]

  defp names_variable?(text) when is_binary(text), do: String.contains?(text, @exchange_names)
  defp names_variable?(list) when is_list(list), do: Enum.any?(list, &names_variable?/1)
  defp names_variable?(map) when is_map(map), do: map |> Map.values() |> names_variable?()
  defp names_variable?(_other), do: false

  # Settings prepared before `:prepared` existed (a pipelines module compiled
  # then embeds them as a literal) are prepared here, per request, until the
  # tenant recompiles.
  defp prepared(%{prepared: prepared}), do: prepared
  defp prepared(%{rewrites: rewrites}), do: Head.prepare(rewrites)

  @impl true
  def editor, do: {:builtin, :transform}

  @impl true
  def describe(settings), do: Settings.describe(settings, @shape)

  # Header values and query values take the tenant's variables, secrets
  # included on the request: both leave the proxy toward the upstream.
  @impl true
  def templates(settings) when is_map(settings) do
    for %{} = rewrite <- List.wrap(Map.get(settings, "rewrites")),
        Map.get(rewrite, "type") in ["headers", "query"],
        key <- ~w(add set modify),
        %{} = values <- [Map.get(rewrite, key)],
        {_name, value} <- values,
        is_binary(value),
        do: {value, kind(settings)}
  end

  def templates(_settings), do: []

  @impl true
  # Header values only: a query value takes tenant variables, no `${…}`.
  def exchange_templates(settings) when is_map(settings) do
    for %{"type" => "headers"} = rewrite <- List.wrap(Map.get(settings, "rewrites")),
        key <- ~w(add set modify),
        %{} = values <- [Map.get(rewrite, key)],
        {name, value} <- values,
        is_binary(value),
        do: {"header #{name}", value}
  end

  def exchange_templates(_settings), do: []

  # A response header goes to the client: a secret there would be handed
  # to whoever made the request.
  defp kind(%{"direction" => "response"}), do: :plain
  defp kind(_settings), do: :secret

  @impl true
  def settings_schema do
    [
      Settings.direction_field(),
      %{
        key: "rewrites",
        type: :list,
        required: false,
        description:
          "The rewrites, applied in order. Each names its type; a response step takes headers only.",
        item: %{tag: "type", variants: Enum.map(@request_types, &variant/1)}
      }
    ]
  end

  # One variant per type `types("request")` lists; a type taken on the
  # request only says so. A type without a clause here fails the schema
  # test rather than going undocumented.
  defp variant(type) do
    only = if type in @response_types, do: %{}, else: %{only: %{"direction" => ["request"]}}
    {description, fields} = type_schema(type)
    Map.merge(%{value: type, description: description, fields: fields}, only)
  end

  defp type_schema("protocol") do
    {"Switches the request to another scheme; the port follows when it is the old scheme's default.",
     [
       %{
         key: "target_protocol",
         type: :enum,
         required: true,
         values: Head.protocols(),
         description: "The scheme to send the request with."
       }
     ]}
  end

  defp type_schema("rewrite_host") do
    {"Sends the request to another host; the Host header follows.",
     [
       %{
         key: "target_host",
         type: :string,
         required: false,
         description: "`host` or `host:port`."
       }
     ]}
  end

  defp type_schema("rewrite_url") do
    {"Sends the request to another URL: scheme, host, port, path and query all come from it.",
     [
       %{
         key: "target_url",
         type: :string,
         required: true,
         description: "An absolute `http` or `https` URL with a host, without spaces."
       }
     ]}
  end

  defp type_schema("headers") do
    {"Adds, sets, changes or removes headers. Names are matched without regard to case and keep the case they are written in.",
     [
       header_map("add", "Headers to add, name to value."),
       header_map("set", "Headers to set, name to value, replacing any of the same name."),
       header_map(
         "modify",
         "Headers to change, name to value; a header the message does not carry is not added."
       ),
       %{
         key: "remove",
         type: :list,
         required: false,
         item: :string,
         description: "Names of headers to remove."
       }
     ]}
  end

  defp type_schema("path") do
    {"Changes the path by an action.",
     [
       %{
         key: "action",
         type: :enum,
         required: true,
         values: Head.path_actions(),
         description:
           "`prefix` puts `value` in front of the path, `strip_prefix` removes it from the front, `rewrite` replaces the path with it."
       },
       %{
         key: "value",
         type: :string,
         required: false,
         description: "The prefix or the new path, without spaces or control characters."
       }
     ]}
  end

  defp type_schema("rewrite") do
    {"Replaces the path.",
     [
       %{
         key: "new_path",
         type: :string,
         required: false,
         description:
           "The new path, without spaces or control characters; a leading `/` is added when missing."
       }
     ]}
  end

  defp type_schema("query") do
    {"Adds, changes or removes query parameters.",
     [
       %{
         key: "add",
         type: :map,
         required: false,
         description:
           "Parameters to add, name to value. A value may hold tenant variables, `{{NAME}}` and `{{secret.NAME}}`."
       },
       %{
         key: "modify",
         type: :map,
         required: false,
         description:
           "Parameters to set, name to value. A value may hold tenant variables, `{{NAME}}` and `{{secret.NAME}}`."
       },
       %{
         key: "remove",
         type: :list,
         required: false,
         item: :string,
         description: "Names of parameters to remove."
       }
     ]}
  end

  defp header_map(key, description) do
    %{
      key: key,
      type: :map,
      required: false,
      description:
        description <>
          " Names must be valid header names; a value may use `${client_ip}`, `${request_id}`, `${timestamp}`, `${method}`, `${path}`, `${allowed_methods}` (on the request only), `${var.<name>}` (or a value inside it, `${var.<name>.<path>}`) and tenant variables, `{{NAME}}` and, on the request, `{{secret.NAME}}`."
    }
  end

  # The type first, so a body action reads as one; then the schema; then
  # what the rewrite writes into the head.
  defp problem(transformation, direction) do
    with nil <- type_problem(value(transformation, "type", :type), direction) do
      case Transformation.changeset(%Transformation{}, transformation) do
        %{valid?: true} -> head_problem(transformation)
        changeset -> Settings.format_changeset_errors(changeset)
      end
    end
  end

  defp type_problem(type, direction) do
    cond do
      type in types(direction) ->
        nil

      type == "body" ->
        ~s{"body" belongs in a Transform step; a Rewrite step changes the head}

      type == nil ->
        "a rewrite needs a type (#{Enum.join(types(direction), ", ")}); " <>
          "a body action belongs in a Transform step"

      direction == "response" and type in @request_types ->
        "a Rewrite step on the response changes headers only, not #{inspect(type)}"

      true ->
        "#{inspect(type)} is not a rewrite on the #{direction} " <>
          "(it takes #{Enum.join(types(direction), ", ")})"
    end
  end

  defp head_problem(transformation) do
    case value(transformation, "type", :type) do
      "headers" ->
        header_name_problem(transformation)

      "protocol" ->
        protocol_problem(value(transformation, "target_protocol", :target_protocol))

      "path" ->
        path_action_problem(transformation) ||
          path_problem(value(transformation, "value", :value))

      "rewrite" ->
        path_problem(value(transformation, "new_path", :new_path))

      "rewrite_url" ->
        url_problem(value(transformation, "target_url", :target_url))

      _other ->
        nil
    end
  end

  # A protocol or path rewrite outside these values would always do nothing.
  defp protocol_problem(protocol) do
    unless protocol in Head.protocols() do
      "target_protocol must be #{Enum.join(Head.protocols(), " or ")}, got #{inspect(protocol)}"
    end
  end

  defp path_action_problem(transformation) do
    action = value(transformation, "action", :action)

    unless action in Head.path_actions() do
      "a path rewrite's action must be one of #{Enum.join(Head.path_actions(), ", ")}, " <>
        "got #{inspect(action)}"
    end
  end

  defp header_name_problem(transformation) do
    named =
      for {key, atom_key} <- [{"add", :add}, {"set", :set}, {"modify", :modify}],
          headers = value(transformation, key, atom_key),
          is_map(headers),
          name <- Map.keys(headers),
          do: name

    removed =
      case value(transformation, "remove", :remove) do
        names when is_list(names) -> names
        _other -> []
      end

    case Enum.find(named ++ removed, &(not header_name?(&1))) do
      nil -> nil
      name -> "#{inspect(name)} is not a valid header name"
    end
  end

  defp header_name?(name) when is_binary(name), do: H1Grammar.token?(name)
  defp header_name?(name) when is_atom(name), do: H1Grammar.token?(Atom.to_string(name))
  defp header_name?(_name), do: false

  defp path_problem(path) when is_binary(path) do
    if String.match?(path, ~r/[\x00-\x20\x7F]/) do
      "path #{inspect(path)} carries a space or a control character"
    end
  end

  defp path_problem(_path), do: nil

  defp url_problem(url) when is_binary(url) and url != "" do
    cond do
      String.match?(url, ~r/[\x00-\x20\x7F]/) ->
        "URL #{inspect(url)} carries a space or a control character"

      match?(
        %URI{scheme: scheme, host: host}
        when scheme in ["http", "https"] and host not in [nil, ""],
        URI.parse(url)
      ) ->
        nil

      true ->
        "URL #{inspect(url)} is not an absolute http or https URL with a host"
    end
  end

  defp url_problem(_url), do: "a URL rewrite needs a target_url"

  defp value(transformation, key, atom_key) do
    Map.get(transformation, key) || Map.get(transformation, atom_key)
  end

  # It fails with no type of its own: what is wrong with its settings the
  # save refuses, and what it cannot do when it runs it skips.
  @impl true
  def raises(_settings), do: []
end
