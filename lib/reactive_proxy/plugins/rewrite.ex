defmodule ReactiveProxy.Plugins.Rewrite do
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
  host, for the same reason. A step stored
  before the checks existed is refused when its pipeline is prepared and
  skipped as unavailable. `H1PoolForwarder` applies the same two checks
  when it rebuilds a request.
  """

  use ReactiveProxy.Plugin,
    id: "rewrite",
    name: "Rewrite",
    description:
      "Changes the head of the request before it is forwarded, or of the response before it is returned: headers, and on the request path, query, host and protocol.",
    feature: nil

  alias ReactiveProxy.Plugins.Transform.Head
  alias ReactiveProxy.Plugins.Transform.Settings
  alias ReactiveProxy.Plugins.Transform.Transformation
  alias ReactiveProxy.Proxy.Streaming.H1Grammar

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

  @impl true
  def requirements(%{direction: :request}), do: [:request]
  def requirements(%{direction: :response, rewrites: [_ | _]}), do: [:response]
  def requirements(_opts), do: []

  @impl true
  def request(request, %{rewrites: rewrites} = opts, _context) do
    transformed = Head.apply_request(request, prepared(opts))
    {:cont, transformed, %{summary: %{rewrites: rewrites}}}
  end

  @impl true
  def response(response, %{rewrites: rewrites} = opts, _context) do
    transformed = Head.apply_response(response, prepared(opts))
    {:cont, transformed, %{summary: %{rewrites: rewrites}}}
  end

  # Settings prepared before `:prepared` existed (a pipelines module compiled
  # then embeds them as a literal) are prepared here, per request, until the
  # tenant recompiles.
  defp prepared(%{prepared: prepared}), do: prepared
  defp prepared(%{rewrites: rewrites}), do: Head.prepare(rewrites)

  @impl true
  def editor, do: ReactiveProxyWeb.PipelinesLive.Plugins.TransformEditor

  @impl true
  def describe(settings), do: Settings.describe(settings, @shape)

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
      "headers" -> header_name_problem(transformation)
      "path" -> path_problem(value(transformation, "value", :value))
      "rewrite" -> path_problem(value(transformation, "new_path", :new_path))
      "rewrite_url" -> url_problem(value(transformation, "target_url", :target_url))
      _other -> nil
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
end
