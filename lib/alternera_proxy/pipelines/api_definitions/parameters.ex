defmodule AlterneraProxy.Pipelines.ApiDefinitions.Parameters do
  @moduledoc """
  The query parameters and request headers a matched chain's own steps
  read, and the drift report's Parameters fact (`ApiDefinitions.Drift`):
  whether the definition declares them.

  `of_chain/1` reads every pipeline in the chain, wrappers and endpoint:

    * its enabled match conditions, and the enabled conditions of its
      enabled nodes (a list under `when`, `conditions`, `skip_lookup_when`
      or `store_when`: a choice's branches, a catch, a cache): a `query`
      condition, a `header` condition, and the legacy `header_exists`,
      `header_equals`, `query_param_exists`, `user_agent` and
      `content_type` ones, by the name they read
      (`Matching.Conditions.field_name/2`);
    * a location a step reads (`Plugin.Location`): `query` and
      `request_headers` with a name. One under a `to`, `target` or
      `targets` key is written, not read;
    * a `${header.<name>}` in any text of a node's settings (a cache key)
      that is a template: of a step whose plugin lists its templates
      (`templates/1`), only those texts, so a text it passes on as it is
      (a Camel step's routes, in Camel's own `${…}`) reads nothing;
    * what cannot be named: a `query` or `request_headers` location
      without a name, a URL location of the query or the whole URL, a
      `${query}`, and a step whose plugin says it may read the request's
      headers or URL, or anything (`StepAnalysis.reads/1`: a Script).
      These are listed in the note, never guessed.

  The steps of an inline For each or Async, and of a pipeline a Call
  runs, are not read; nor what a plugin reads without saying so.

  `fact/3` compares those reads with the operation's declared `query` and
  `header` parameters (`Operations`, the `apiKey` security schemes
  included), one-directionally: a parameter a step reads that the
  definition does not declare is drift (`:pipeline_only`); one the
  definition declares that no step reads is not (the upstream may read
  it), only a line of the note. A header is matched in any case.
  Headers OpenAPI does not describe as parameters (`Accept`,
  `Content-Type`, `Authorization`) and the ones a proxy and its clients
  send on every request (`Host`, `User-Agent`, `X-Forwarded-*`,
  conditional and tracing headers, the proxy's own `Alternera-*`) are not
  compared.
  """

  alias AlterneraProxy.Matching.Conditions
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.Refs.Walk
  alias AlterneraProxy.Pipelines.StepAnalysis
  alias AlterneraProxy.Pipelines.StepKinds

  require Logger

  @type read :: %{in: String.t(), name: String.t(), pipeline: map(), where: String.t()}
  @type unknown :: %{pipeline: map(), where: String.t(), what: String.t()}

  @not_compared ~w(accept accept-charset accept-encoding accept-language authorization
                   cache-control connection content-encoding content-length content-type cookie
                   forwarded host if-match if-modified-since if-none-match if-range
                   if-unmodified-since origin pragma range referer te traceparent tracestate
                   upgrade user-agent via x-real-ip x-request-id)
  @not_compared_prefixes ~w(x-forwarded- alternera-)

  @written_keys ["to", "target", "targets", :to, :target, :targets]
  @settings_keys ["settings", :settings, "configuration", :configuration]
  @header_template ~r/\$\{header\.([^}]+)\}/
  @unknown_fields ~w(req req.headers req.query req.url)
  @condition_lists ~w(when conditions skip_lookup_when store_when)

  @doc "What the steps of `chain` (outermost first) read: `{reads, unknowns}`."
  @spec of_chain([map()]) :: {[read()], [unknown()]}
  def of_chain(chain) do
    found =
      Enum.flat_map(chain, fn pipeline ->
        matched =
          pipeline
          |> Map.get(:conditions)
          |> List.wrap()
          |> Enum.flat_map(&condition(&1, pipeline, "match condition"))

        sections = Flow.sections(pipeline)

        nodes =
          Enum.flat_map(Flow.names(), fn section ->
            sections[section]
            |> nodes(section)
            |> Enum.flat_map(fn {node, label} -> node_reads(node, label, pipeline) end)
          end)

        matched ++ nodes
      end)

    {for({:read, read} <- found, do: read), for({:unknown, unknown} <- found, do: unknown)}
  end

  # Every enabled node below `nodes`, with how a note names it; not what
  # an inline For each or Async holds, nor what a disabled container does.
  defp nodes(nodes, section) when is_list(nodes) do
    nodes
    |> Node.without_inline()
    |> Node.flatten(section, skip_disabled: true)
    |> Enum.flat_map(fn {node, path} ->
      if is_map(node) and not Node.disabled?(node),
        do: [{node, Node.id(node) || path}],
        else: []
    end)
  end

  defp nodes(_other, _section), do: []

  # A node's own reads: its maps and texts, its children's lists left to
  # their own nodes.
  defp node_reads(node, label, pipeline) do
    where = "step #{label}"
    own = Map.drop(node, ["steps", :steps, "otherwise", :otherwise])

    values =
      own
      |> drop_child_steps()
      |> Walk.values()

    templates = template_texts(node)

    located =
      Enum.flat_map(values, fn
        {path, %{} = map} ->
          map_reads(map, path, pipeline, where)

        {path, text} ->
          if template?(path, text, templates),
            do: text_reads(text, pipeline, where),
            else: []
      end)

    located ++ analysed(node, pipeline, where)
  end

  # A choice's branches and a try's catches keep their conditions here,
  # their steps go.
  defp drop_child_steps(node) do
    Enum.reduce(["branches", :branches, "catches", :catches], node, fn key, acc ->
      case Map.get(acc, key) do
        list when is_list(list) ->
          Map.put(
            acc,
            key,
            Enum.map(list, fn
              %{} = item -> Map.drop(item, ["steps", :steps])
              other -> other
            end)
          )

        _other ->
          acc
      end
    end)
  end

  defp map_reads(map, path, pipeline, where) do
    cond do
      written?(path) -> []
      Map.has_key?(map, "in") -> location(map, pipeline, where)
      condition?(path) -> condition(map, pipeline, where)
      true -> []
    end
  end

  defp written?(path), do: Enum.any?(path, &(&1 in @written_keys))

  # A member of a list of conditions: a branch's or a catch's `when`, a
  # cache's `skip_lookup_when` or `store_when`, a step's `conditions`.
  defp condition?(path) do
    case Enum.take(path, -2) do
      [key, index] when is_integer(index) -> to_string(key) in @condition_lists
      _other -> false
    end
  end

  defp location(%{"in" => "query"} = location, pipeline, where),
    do: named("query", location["name"], pipeline, where, "every query parameter")

  defp location(%{"in" => "request_headers"} = location, pipeline, where),
    do: named("header", location["name"], pipeline, where, "every request header")

  defp location(%{"in" => "url"} = location, pipeline, where) do
    case location["name"] do
      name when name in [nil, "", "query"] ->
        [unknown(pipeline, where, "the query string whole")]

      _part ->
        []
    end
  end

  defp location(_location, _pipeline, _where), do: []

  defp named(place, name, pipeline, where, _whole) when is_binary(name) and name != "",
    do: [read(place, name, pipeline, where)]

  defp named(_place, _name, pipeline, where, whole), do: [unknown(pipeline, where, whole)]

  defp condition(%{} = condition, pipeline, where) do
    if Map.get(condition, "enabled") in [false, "false"] do
      []
    else
      case condition_read(condition) do
        {place, name} when is_binary(name) and name != "" -> [read(place, name, pipeline, where)]
        _none -> []
      end
    end
  end

  defp condition(_condition, _pipeline, _where), do: []

  defp condition_read(%{"type" => type} = c) when type in ["header", "headers"],
    do: {"header", Conditions.field_name(c, :header)}

  defp condition_read(%{"type" => "query"} = c), do: {"query", Conditions.field_name(c, :query)}
  defp condition_read(%{"type" => "header_exists", "value" => name}), do: {"header", name}
  defp condition_read(%{"type" => "header_equals", "name" => name}), do: {"header", name}
  defp condition_read(%{"type" => "query_param_exists", "value" => name}), do: {"query", name}
  defp condition_read(%{"type" => "user_agent"}), do: {"header", "User-Agent"}
  defp condition_read(%{"type" => "content_type"}), do: {"header", "Content-Type"}
  defp condition_read(_condition), do: nil

  # The texts of a step's settings its plugin fills in as templates
  # (`templates/1`), or nil when the plugin cannot say: then every text
  # counts. A text the plugin passes on as it is, such as a Camel step's
  # routes written in the step (Camel's own `${header.…}`), reads nothing
  # of the request.
  defp template_texts(node) do
    with true <- Node.type(node) == :step,
         id when is_binary(id) <- Node.step_kind(node),
         {:ok, module} <- StepKinds.fetch(id),
         true <- function_exported?(module, :templates, 1) do
      node |> Node.settings() |> module.templates() |> MapSet.new(&elem(&1, 0))
    else
      _cannot_say -> nil
    end
  rescue
    exception ->
      Logger.error(
        "[ApiDefinitions.Parameters] the templates of step #{inspect(Node.id(node))} " <>
          "could not be read, so every text of it counts: " <>
          Exception.format(:error, exception, __STACKTRACE__)
      )

      nil
  end

  defp template?(_path, _text, nil), do: true

  defp template?([key | _rest], text, templates) when key in @settings_keys,
    do: MapSet.member?(templates, text)

  defp template?(_path, _text, _templates), do: true

  defp text_reads(text, pipeline, where) do
    headers =
      for [_all, name] <- Regex.scan(@header_template, text),
          do: read("header", String.trim(name), pipeline, where)

    if String.contains?(text, "${query}"),
      do: [unknown(pipeline, where, "the query string whole") | headers],
      else: headers
  end

  defp analysed(node, pipeline, where) do
    if Node.type(node) == :step and is_binary(Node.step_kind(node)) do
      case StepAnalysis.reads(%{
             "plugin" => Node.step_kind(node),
             "settings" => Node.settings(node)
           }) do
        %{unknown: true} ->
          [unknown(pipeline, where, "anything of the request")]

        %{fields: fields} when is_list(fields) ->
          if Enum.any?(fields, &(&1 in @unknown_fields)),
            do: [unknown(pipeline, where, "the request's headers or URL")],
            else: []

        _nothing ->
          []
      end
    else
      []
    end
  end

  defp read(place, name, pipeline, where),
    do: {:read, %{in: place, name: name, pipeline: pipeline, where: where}}

  defp unknown(pipeline, where, what),
    do: {:unknown, %{pipeline: pipeline, where: where, what: what}}

  # ---- The fact ---------------------------------------------------------------

  @doc """
  The Parameters fact of `operation` for `{reads, unknowns}` (`of_chain/1`),
  or nil when the chain's steps read nothing compared and nothing unknown.
  `endpoint` is the pipeline the notes call "the pipeline".
  """
  @spec fact(map(), {[read()], [unknown()]}, map()) :: map() | nil
  def fact(operation, {reads, unknowns}, endpoint) do
    reads = Enum.filter(reads, &compared?/1)

    if reads == [] and unknowns == [] do
      nil
    else
      declared =
        operation
        |> Map.get(:parameters, [])
        |> Enum.filter(&(&1.in in ["query", "header"] and compared?(&1)))

      declared_keys = MapSet.new(declared, &key/1)
      read_keys = MapSet.new(reads, &key/1)

      undeclared =
        reads
        |> Enum.reject(&MapSet.member?(declared_keys, key(&1)))
        |> Enum.group_by(&key/1)
        |> Enum.sort()

      unread = Enum.reject(declared, &MapSet.member?(read_keys, key(&1)))

      notes =
        Enum.map(undeclared, fn {_key, [first | _] = reads} ->
          "#{shown(first)} is not in the definition: read by " <>
            (reads |> Enum.map(&whose(&1, endpoint)) |> Enum.uniq() |> Enum.join(", "))
        end) ++
          Enum.map(unknowns, fn unknown ->
            "#{upcase_first(whose(unknown, endpoint))} may read #{unknown.what}: not compared"
          end) ++
          unread_line(unread)

      %{
        fact: :parameters,
        label: "Parameters",
        definition: names(declared),
        pipeline: names(reads),
        status: if(undeclared == [], do: :same, else: :pipeline_only),
        note: if(notes == [], do: nil, else: Enum.join(notes, "\n")),
        to_definition_only: false,
        findings: %{
          undeclared:
            Enum.map(undeclared, fn {_key, [first | _]} -> Map.take(first, [:in, :name]) end)
        }
      }
    end
  end

  defp compared?(%{in: "header", name: name}) do
    lower = String.downcase(name)
    lower not in @not_compared and not String.starts_with?(lower, @not_compared_prefixes)
  end

  defp compared?(_query), do: true

  defp key(%{in: "header", name: name}), do: {"header", String.downcase(name)}
  defp key(%{in: place, name: name}), do: {place, name}

  defp shown(%{in: place, name: name}), do: "#{place} #{name}"

  defp names([]), do: nil

  defp names(parameters),
    do: parameters |> Enum.uniq_by(&key/1) |> Enum.map(&shown/1) |> Enum.sort()

  defp upcase_first(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest

  defp unread_line([]), do: []

  defp unread_line(unread) do
    [
      "No step reads #{unread |> Enum.map(&shown/1) |> Enum.sort() |> Enum.join(", ")}, " <>
        "which the definition declares (the upstream may): not drift"
    ]
  end

  defp whose(%{pipeline: pipeline, where: where}, endpoint) do
    if pipeline.id == endpoint.id,
      do: "the pipeline's #{where}",
      else: "pipeline #{pipeline.name}'s #{where}"
  end
end
