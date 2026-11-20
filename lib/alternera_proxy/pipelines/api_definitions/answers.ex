defmodule AlterneraProxy.Pipelines.ApiDefinitions.Answers do
  @moduledoc """
  The answers a matched chain's own steps can give, and the drift report's
  Answers fact (`ApiDefinitions.Drift`): whether the definition's
  `responses` cover them.

  `of_chain/1` reads the stored sections (`Pipelines.Flow.sections/1`) of
  every pipeline in the chain, wrappers and endpoint, and lists each
  enabled step that answers the client:

    * a Respond step, anywhere in Before, the Implementation, After or On
      error, inside a choice, a try (body or catch) or an around container
      too: its status (`200` when it gives none), its content type (a
      `Content-Type` among its headers, else its `content_type`) and its
      body (`body`; `body_from` is computed);
    * a Fail step with a status, when that status can reach the client:
      the status of the error answer the client gets when nothing answers
      the error, or that an On error passes on with `${error.status}`
      (`Pipelines.ErrorAnswer.status/1`: a status outside 200..599, or 204,
      205 or 304, answers 500, raised on purpose). It is left out when it does not fail
      (`on_error: continue`), when a catch keeps its error (the first
      catch that takes its type, with no When conditions and Then: Go on;
      a try around the step, or for a Fail in After the try around the
      next outer pipeline's Continue), or when the first On error the error
      reaches, the failing pipeline's and then outward, answers for sure
      (a top-level Respond) and none of its Respond steps has a computed
      status. Those catches' and On errors' own steps are read. A Fail
      without a status answers 500, and is not
      listed;
    * a step of another plugin: the statuses its plugin's `responses/1`
      gives (`AlterneraProxy.Plugin`: Serve API's 200, a script's
      literal `outputs.status = N`, a refusal skipped to After), `:others`
      as a computed status; and each error type its `raises/1` declares
      with a status (`{type, status}`, a Response cache's `cache_miss`
      504), when that status can reach the client as a Fail's does. Its
      content type and body are not read.

  A value that holds a template (`${…}`, a tenant variable `{{NAME}}`) is
  computed: it is listed as such and never guessed. The steps of an inline
  For each or Async, and of a pipeline a Call runs, are not read; nor is
  what an upstream answers.

  `fact/5` compares those answers with the operation, one-directionally:

    * a literal status the definition does not cover is drift
      (`:pipeline_only`); a status covers itself, its `4XX`-style range
      covers it, `default` covers nothing;
    * for a covered status, a Respond step's content type that none of the
      response's media types accepts, a body where the response has no
      content, no body where it has some, or a literal JSON body that does
      not match the response's JSON schema is drift (`:differs`); the
      schema of a media type that is not JSON is not checked;
    * a status the definition lists that no step gives is not drift (the
      upstream may answer it), only a line of the note.
  """

  require Logger

  alias AlterneraProxy.Pipelines.ApiDefinitions.Compile
  alias AlterneraProxy.Pipelines.ApiDefinitions.Operations
  alias AlterneraProxy.Pipelines.ApiDefinitions.ReadWriteOnly
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.SchemaRegistry.Closure
  alias AlterneraProxy.Pipelines.StepKinds
  alias AlterneraProxy.Plugin.Provisional.JsonSchema

  @log "[ApiDefinitions.Answers]"

  @type value :: {:literal, term()} | {:computed, String.t()} | nil
  @type answer :: %{
          pipeline: map(),
          step: String.t(),
          kind: :respond | :fail | :step | :error,
          plugin: String.t() | nil,
          status: 100..599 | {:computed, String.t()},
          content_type: value(),
          body: value()
        }

  @doc "The answers the steps of `chain` (outermost first) can give, in walk order."
  @spec of_chain([map()]) :: [answer()]
  def of_chain(chain) do
    chain
    |> Enum.with_index()
    |> Enum.flat_map(fn {pipeline, index} ->
      sections = Flow.sections(pipeline)

      Enum.flat_map(Flow.names(), fn section ->
        (sections[section] || [])
        |> nodes(section, [])
        |> Enum.flat_map(fn {node, path, tries} ->
          answer(node, path, pipeline, {chain, index, section, tries})
        end)
      end)
    end)
  end

  # Every enabled node below `nodes`, with its path and the catches of
  # each try whose body holds it, innermost first. `Node.walk/4` does not
  # carry what a node sits in, which a Fail's answer depends on. A failure
  # in a catch goes to the try around that try, so a catch adds nothing.
  defp nodes(nodes, parent, tries) when is_list(nodes) do
    nodes
    |> Enum.with_index()
    |> Enum.flat_map(fn {node, index} ->
      path = "#{parent}/#{index}"

      cond do
        not is_map(node) or Node.disabled?(node) ->
          []

        Node.type(node) == :step ->
          # An inline For each or Async is a pipeline of its own.
          [{node, path, tries}]

        true ->
          node
          |> Node.children()
          |> Enum.flat_map(fn
            {"try", list} -> nodes(list, "#{path}/try", [catches(node) | tries])
            {segment, list} -> nodes(list, "#{path}/#{segment}", tries)
          end)
      end
    end)
  end

  defp nodes(_other, _parent, _tries), do: []

  defp catches(try), do: try |> Map.get("catches", Map.get(try, :catches)) |> List.wrap()

  defp answer(node, path, pipeline, place) do
    settings = Node.settings(node)
    label = Node.id(node) || path

    kind = Node.step_kind(node)

    case kind do
      "respond" ->
        [
          %{
            pipeline: pipeline,
            step: label,
            kind: :respond,
            plugin: kind,
            status: respond_status(Map.get(settings, "status", 200)),
            content_type: content_type(settings),
            body: body(settings)
          }
        ]
        |> Enum.reject(&is_nil(&1.status))

      "fail" ->
        status = fail_status(Map.get(settings, "status"))

        if is_integer(status) and fails?(node) and reaches?(fail_type(settings), place),
          do: [
            %{
              pipeline: pipeline,
              step: label,
              kind: :fail,
              plugin: kind,
              status: status,
              content_type: nil,
              body: nil
            }
          ],
          else: []

      nil ->
        []

      plugin ->
        plugin_answers(to_string(plugin), node, label, pipeline, place)
    end
  end

  # Another plugin's step: what its `responses/1` answers, and the errors
  # its `raises/1` declares with a status that reach the client.
  defp plugin_answers(plugin, node, label, pipeline, {_chain, _index, section, _tries} = place) do
    settings = Flow.with_section_direction(Node.settings(node), section)

    case StepKinds.fetch(plugin) do
      {:ok, module} ->
        answer = %{pipeline: pipeline, step: label, plugin: plugin, content_type: nil, body: nil}

        own =
          for status <- callback(module, :responses, settings),
              status = step_status(status),
              do: Map.merge(answer, %{kind: :step, status: status})

        errors =
          for {type, status} <- callback(module, :raises, settings),
              is_integer(status),
              fails?(node),
              reaches?(type, place),
              do: Map.merge(answer, %{kind: :error, status: status})

        Enum.uniq_by(own ++ errors, &{&1.kind, &1.status})

      :error ->
        []
    end
  end

  defp callback(module, name, settings) do
    if Code.ensure_loaded?(module) and function_exported?(module, name, 1),
      do: List.wrap(apply(module, name, [settings])),
      else: []
  rescue
    error ->
      Logger.error("#{@log} #{inspect(module)}.#{name}/1 raised: #{Exception.message(error)}")
      []
  end

  defp step_status(:others), do: {:computed, "set when it runs"}
  defp step_status(status) when is_integer(status) and status in 100..599, do: status
  defp step_status(_invalid), do: nil

  # A step whose failure policy is Go on (`on_error: continue`) records
  # its failure and the steps after it run.
  defp fails?(node), do: Map.get(node, "on_error", Map.get(node, :on_error)) != "continue"

  defp fail_type(settings) do
    case settings["type"] do
      type when is_binary(type) and type != "" -> String.trim(type)
      _none -> "failed"
    end
  end

  # ---- Whether a Fail's status can reach the client ---------------------------

  # The error goes to the tries around the step, innermost first; one on
  # the response side then surfaces at the next outer pipeline's pivot,
  # where a try around its Continue may catch it; what is not caught goes
  # to On error, the failing pipeline's first (the next outer one's for a
  # Fail in On error itself) and then outward. Its status reaches the
  # client unless a catch takes it for good or an On error answers with a
  # status of its own; an On error that may answer with a computed status
  # (`${error.status}`) may pass it on.
  defp reaches?(type, {chain, index, section, tries}) do
    pivot =
      if section == "after" and index > 0,
        do: [pivot_catches(Enum.at(chain, index - 1))],
        else: []

    caught? = Enum.any?(tries ++ pivot, &(catch_outcome(&1, type) == :caught))
    first = if section == "on_error", do: index - 1, else: index

    not caught? and
      Enum.reduce_while(first..0//-1, true, fn at, _reaches ->
        case on_error_outcome(Flow.sections(Enum.at(chain, at))["on_error"] || []) do
          :answers -> {:halt, false}
          :may_pass_status -> {:halt, true}
          :passes -> {:cont, true}
        end
      end)
  end

  defp pivot_catches(pipeline) do
    (Flow.sections(pipeline)["implementation"] || [])
    |> Enum.find(&(is_map(&1) and Node.type(&1) == :try and Flow.pivot_try?(&1)))
    |> case do
      nil -> []
      try -> if Node.disabled?(try), do: [], else: catches(try)
    end
  end

  # The first catch that takes the error runs. It keeps it when it goes
  # on (`then: continue`) and has no When conditions; one with conditions
  # may not take it, one that propagates passes it on.
  defp catch_outcome(catches, type) do
    case Enum.find(catches, &takes?(&1, type)) do
      nil ->
        :passes

      handler ->
        conditions =
          handler
          |> Map.get("when", Map.get(handler, :when))
          |> List.wrap()
          |> Enum.reject(&(is_map(&1) and Map.get(&1, "enabled") in [false, "false"]))

        then = Map.get(handler, "then", Map.get(handler, :then))
        if conditions == [] and then != "propagate", do: :caught, else: :passes
    end
  end

  defp takes?(%{} = handler, type) do
    case handler |> Map.get("errors", Map.get(handler, :errors)) |> List.wrap() do
      [] -> true
      errors -> "*" in errors or type in errors
    end
  end

  defp takes?(_handler, _type), do: false

  # An On error answers for sure with a top-level Respond; any Respond in
  # it with a computed status may pass the error's status on.
  defp on_error_outcome(steps) do
    responds =
      steps
      |> nodes("on_error", [])
      |> Enum.filter(fn {node, _path, _tries} -> Node.step_kind(node) == "respond" end)
      |> Enum.map(fn {node, _path, _tries} ->
        respond_status(Map.get(Node.settings(node), "status", 200))
      end)

    top_level? =
      Enum.any?(
        steps,
        &(is_map(&1) and not Node.disabled?(&1) and Node.step_kind(&1) == "respond")
      )

    cond do
      Enum.any?(responds, &match?({:computed, _}, &1)) -> :may_pass_status
      top_level? -> :answers
      true -> :passes
    end
  end

  defp respond_status(status) when is_integer(status) and status in 100..599, do: status

  defp respond_status(status) when is_binary(status) do
    trimmed = String.trim(status)

    cond do
      template?(trimmed) -> {:computed, trimmed}
      match?({_n, ""}, Integer.parse(trimmed)) -> respond_status(String.to_integer(trimmed))
      true -> nil
    end
  end

  # A status the save refuses: no answer to compare.
  defp respond_status(_status), do: nil

  defp fail_status(status) when is_integer(status) and status in 100..599,
    do: if(status in 200..599 and status not in [204, 205, 304], do: status, else: 500)

  defp fail_status(status) when is_binary(status) do
    case Integer.parse(String.trim(status)) do
      {number, ""} -> fail_status(number)
      _other -> nil
    end
  end

  defp fail_status(_status), do: nil

  # A Content-Type among the headers wins over `content_type`.
  defp content_type(settings) do
    header =
      Enum.find_value(List.wrap(settings["headers"]), fn
        %{"name" => name, "value" => value} when is_binary(name) and is_binary(value) ->
          if String.downcase(String.trim(name)) == "content-type", do: value

        _other ->
          nil
      end)

    case header || settings["content_type"] do
      nil -> nil
      text when is_binary(text) -> text_value(String.trim(text))
      _other -> nil
    end
  end

  defp body(%{"body_from" => %{} = location}),
    do: {:computed, "body_from #{location["in"]}"}

  defp body(%{"body" => ""}), do: {:literal, ""}
  defp body(%{"body" => body}) when is_binary(body), do: text_value(body)
  defp body(_settings), do: {:literal, ""}

  defp text_value(""), do: nil

  defp text_value(text) do
    if template?(text), do: {:computed, text}, else: {:literal, text}
  end

  defp template?(text), do: String.contains?(text, ["${", "{{"])

  @doc "Whether any of `answers` has a literal body a schema may check."
  @spec checks_body?([answer()]) :: boolean()
  def checks_body?(answers),
    do: Enum.any?(answers, &match?(%{body: {:literal, text}} when text != "", &1))

  # ---- The fact ---------------------------------------------------------------

  @doc """
  The Answers fact of `operation` for `answers` (`of_chain/1`), or nil when
  the chain's steps give none. `document` and `lookup` (a
  `SchemaRegistry.Closure.lookup`) make a response's schema self-contained
  to check a literal body; `endpoint` is the pipeline the notes call "the
  pipeline".
  """
  @spec fact(Operations.t(), [answer()], map(), map(), Closure.lookup()) :: map() | nil
  def fact(_operation, [], _document, _endpoint, _lookup), do: nil

  def fact(operation, answers, document, endpoint, lookup) do
    keys = operation.responses |> Map.keys() |> Enum.reject(&(&1 == "default"))
    content = Map.get(operation, :response_content, %{})

    {computed, literal} = Enum.split_with(answers, &match?({:computed, _}, &1.status))
    {covered, uncovered} = Enum.split_with(literal, &covering(&1.status, keys))

    mismatches =
      Enum.flat_map(covered, fn answer ->
        key = covering(answer.status, keys)
        mismatch(answer, Map.get(content, key, %{}), document, lookup, endpoint)
      end)

    given = literal |> Enum.map(& &1.status) |> MapSet.new()

    unanswered =
      Enum.reject(keys, fn key -> Enum.any?(given, &(covering(&1, [key]) == key)) end)

    notes =
      uncovered_lines(uncovered, endpoint) ++
        mismatches ++
        computed_lines(computed, endpoint) ++
        unchecked_lines(covered, endpoint) ++
        unanswered_lines(unanswered)

    status =
      cond do
        uncovered != [] -> :pipeline_only
        mismatches != [] -> :differs
        true -> :same
      end

    %{
      fact: :answers,
      label: "Answers",
      definition: if(keys == [], do: nil, else: Enum.sort(keys)),
      pipeline: produced(answers),
      status: status,
      note: if(notes == [], do: nil, else: Enum.join(notes, "\n")),
      to_definition_only: false,
      findings: %{
        uncovered: uncovered |> Enum.map(&finding/1) |> Enum.uniq(),
        media_types: media_types(covered, keys, content)
      }
    }
  end

  # An uncovered answer as a fix needs it: no pipeline, no step.
  defp finding(answer) do
    %{
      status: answer.status,
      kind: answer.kind,
      content_type: literal(answer.content_type),
      body?: answer.kind == :respond and answer.body != {:literal, ""}
    }
  end

  defp literal({:literal, text}), do: text
  defp literal(_value), do: nil

  # `{status key, content type}` of each covered Respond whose literal
  # content type none of its response's media types accepts.
  defp media_types(covered, keys, content) do
    for %{kind: :respond, content_type: {:literal, given}} = answer <- covered,
        key = covering(answer.status, keys),
        media = Map.get(content, key, %{}),
        media != %{},
        not Enum.any?(Map.keys(media), &accepts?(&1, given)),
        uniq: true,
        do: {key, given}
  end

  # The definition's key that covers `status`: itself, else its range.
  defp covering(status, keys) when is_integer(status) do
    exact = Integer.to_string(status)
    range = "#{div(status, 100)}XX"

    if exact in keys, do: exact, else: Enum.find(keys, &(String.upcase(&1) == range))
  end

  defp produced(answers) do
    answers
    |> Enum.map(fn
      %{status: {:computed, text}} -> "computed (#{text})"
      %{status: status} -> Integer.to_string(status)
    end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp uncovered_lines(uncovered, endpoint) do
    uncovered
    |> Enum.group_by(& &1.status)
    |> Enum.sort()
    |> Enum.map(fn {status, answers} ->
      "#{status} is not in the definition: #{Enum.map_join(answers, ", ", &whose(&1, endpoint))}"
    end)
  end

  defp computed_lines(computed, endpoint) do
    Enum.map(computed, fn %{status: {:computed, text}} = answer ->
      "The status of #{whose(answer, endpoint)} is computed (#{text}): not compared"
    end)
  end

  # Covered Respond answers whose body the report could not read.
  defp unchecked_lines(covered, endpoint) do
    case Enum.filter(covered, &(&1.kind == :respond and match?({:computed, _}, &1.body))) do
      [] ->
        []

      answers ->
        [
          "Not checked, its body is computed: " <>
            Enum.map_join(answers, ", ", &"#{whose(&1, endpoint)} (#{&1.status})")
        ]
    end
  end

  defp unanswered_lines([]), do: []

  defp unanswered_lines(keys) do
    [
      "No step answers #{keys |> Enum.sort() |> Enum.join(", ")}, which the definition lists " <>
        "(the upstream may): not drift"
    ]
  end

  defp whose(answer, endpoint) do
    step = "#{kind_name(answer)} step #{answer.step}"

    if answer.pipeline.id == endpoint.id,
      do: "the pipeline's #{step}",
      else: "pipeline #{answer.pipeline.name}'s #{step}"
  end

  defp kind_name(%{kind: :respond}), do: "Respond"
  defp kind_name(%{kind: :fail}), do: "Fail"
  defp kind_name(%{plugin: plugin}), do: plugin

  # ---- One covered answer against its response ------------------------------

  # A Fail answers in the proxy's error format: its status alone is the
  # step's; another plugin's content type and body are not read.
  defp mismatch(%{kind: kind}, _content, _document, _lookup, _endpoint)
       when kind in [:fail, :step, :error],
       do: []

  defp mismatch(answer, content, document, lookup, endpoint) do
    who = "#{answer.status} from #{whose(answer, endpoint)}"

    case {content == %{}, answer.body} do
      {true, {:literal, ""}} ->
        []

      {true, {:literal, _text}} ->
        ["#{who} sends a body; the definition gives no content for it"]

      {true, _computed} ->
        []

      {false, {:literal, ""}} ->
        ["#{who} sends no body; the definition gives content for it"]

      {false, body} ->
        case media_type(answer.content_type, content, body) do
          {:mismatch, line} -> ["#{who}: #{line}"]
          {:ok, type} -> json_schema_lines(who, type, body, content[type], document, lookup)
          :unknown -> []
        end
    end
  end

  # The media type of `content` the answer's body is checked as: the one
  # its content type matches, else (none or computed) the JSON one.
  defp media_type({:literal, given}, content, _body) do
    case Enum.find(Map.keys(content), &accepts?(&1, given)) do
      nil ->
        {:mismatch,
         "Content-Type #{given}; the definition gives #{content |> Map.keys() |> Enum.sort() |> Enum.join(", ")}"}

      type ->
        {:ok, type}
    end
  end

  defp media_type(nil, _content, {:literal, _text}),
    do: {:mismatch, "it sends no Content-Type; the definition gives content for it"}

  defp media_type(_computed, content, _body) do
    case Enum.find(Map.keys(content), &Operations.json_type?/1) do
      nil -> :unknown
      type -> {:ok, type}
    end
  end

  defp accepts?(range, given) do
    [range_type, range_sub] = split(range)
    [type, sub] = split(given)

    (range_type == "*" or range_type == type) and (range_sub == "*" or range_sub == sub)
  end

  defp split(media) do
    base = media |> String.split(";") |> hd() |> String.trim() |> String.downcase()

    case String.split(base, "/", parts: 2) do
      [type, sub] -> [type, sub]
      [type] -> [type, ""]
    end
  end

  # Only a JSON media type's schema is a check of the body as JSON; the
  # schema of `text/plain` or `application/xml` describes text the report
  # does not parse.
  defp json_schema_lines(who, type, body, schema, document, lookup) do
    if Operations.json_type?(type),
      do: schema_lines(who, body, schema, document, lookup),
      else: []
  end

  defp schema_lines(who, {:literal, text}, %{} = schema, document, lookup) do
    with {:ok, value} <- decode(text),
         {:ok, schema} <- self_contained(document, schema, lookup) do
      case JsonSchema.run(schema, value) do
        :ok ->
          []

        {:error, errors} ->
          ["#{who}: the body does not match the schema (#{JsonSchema.summary(errors, 3)})"]

        {:invalid_schema, reason} ->
          Logger.warning("#{@log} a response schema does not build: #{reason}")
          ["#{who}: not checked, the definition's schema does not build (#{reason})"]
      end
    else
      :not_json -> ["#{who}: the body is not JSON; the schema is a JSON schema"]
      {:error, reason} -> ["#{who}: not checked, #{reason}"]
    end
  end

  defp schema_lines(_who, _body, _schema, _document, _lookup), do: []

  defp decode(text) do
    case Jason.decode(text) do
      {:ok, value} -> {:ok, value}
      {:error, _reason} -> :not_json
    end
  end

  # Made whole and as a response sees it: a required `writeOnly` property
  # is not expected (`ReadWriteOnly`), as in every other body check.
  defp self_contained(document, schema, lookup) do
    case Compile.schema(document, schema, lookup) do
      {:ok, schema} ->
        {:ok, ReadWriteOnly.for_direction(schema, :response)}

      {:error, reason} ->
        Logger.warning("#{@log} a response schema could not be made whole: #{reason}")
        {:error, "the definition's schema could not be read (#{reason})"}
    end
  end
end
