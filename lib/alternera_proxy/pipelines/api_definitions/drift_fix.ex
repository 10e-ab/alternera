defmodule AlterneraProxy.Pipelines.ApiDefinitions.DriftFix do
  @moduledoc """
  The fixes of a drift report (`ApiDefinitions.Drift`): for each fact that
  drifts, what changing the definition or the pipeline would do, which of
  the two is suggested, and the chosen ones made into a new definition text
  and changed pipelines. Nothing is saved here: the Fix drifts wizard and
  the MCP tools save what `plan/3` gives.

  Only the saved side is fixed (`report.side == :saved`): the live side is
  what releases serve, and a fix is a change to the candidates.

  ## What a fact can be fixed with

    * `:name`, `:summary`: the operation's `operationId` / `summary` set
      to the pipeline's name / description, or the pipeline's name /
      description set to the definition's. The definition is suggested,
      except for a summary the pipeline has no description for.
    * `:request_body`, `:responses`: in the definition, the JSON schema of
      the request body, or of each status the pipeline's Validate JSON
      checks (`schemas` by status), set to the step's; one schema for every
      status has no place in the definition. In the pipeline, its
      Validate JSON step replaced by a Validate API definition step on
      this definition that checks the body alone (`path`, `query`,
      `headers` and, in After, `status` off; `on_invalid` and the To rows
      carried over), or one added at the start of the side when it has
      none. Only the endpoint's own step is replaced: a wrapper's checks
      other operations too. The pipeline is suggested when the two
      schemas differ, the definition when it states none, nothing when
      the pipeline checks nothing (adding a check refuses traffic that
      passes today).
    * `:security`: the scopes of the operation's one security scheme set
      to the pipeline's access scopes, on the operation; with no
      requirement, the document's only `oauth2` or `openIdConnect`
      scheme. Definition only, as the report says.
    * `:answers`: a response added for each status the chain's steps
      answer and the definition does not cover (its reason phrase as the
      description, a Respond's literal content type as its content), and a
      Respond's content type added to the response it is not in.
      Definition only: a Respond or Fail removed changes what the
      pipeline does.
    * `:parameters`: each query parameter and header the chain reads and
      the definition does not declare added to the operation's
      `parameters` as a string. Definition only.
    * `:path_params`: no fix. Renaming a path's parameters renames them
      for every operation under it, and a pipeline's path decides what it
      matches.

  A fact without a fix says why (`reason`). An option says what it writes
  (`detail`) and what applying it leaves to be done by hand (`manual`, a
  list of sentences, empty for most): the answers' fix writes a content
  type without a schema, and nothing for a body without a literal
  Content-Type.

  ## Applying

  `plan/3` takes the ids of the chosen options (`option.id`), suggests
  again from the report it is given (the caller reads a fresh one), and
  applies the chosen ones that are still offered: an option no longer
  there is skipped with a reason, as is a fact with both its sides chosen.
  The definition's options are applied in turn to each operation's map,
  so two facts that both touch `responses` add up, and the changed keys
  are written into the text in place (`SourceText.put_operation_fields/4`).
  A pipeline's options are applied in turn to its stored map.
  """

  alias AlterneraProxy.Pipelines.ApiDefinitions.Contract
  alias AlterneraProxy.Pipelines.ApiDefinitions.Operations
  alias AlterneraProxy.Pipelines.ApiDefinitions.SourceText
  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.StepKinds
  alias AlterneraProxy.Pipelines.YamlSource
  alias Plug.Conn.Status

  @type side :: :definition | :pipeline

  @type option :: %{
          id: String.t(),
          side: side(),
          title: String.t(),
          detail: String.t() | nil,
          manual: [String.t()],
          pipeline: map() | nil,
          edit: (map() -> map())
        }

  @type item :: %{
          operation: String.t(),
          fact: atom(),
          label: String.t(),
          options: [option()],
          suggested: side() | nil,
          reason: String.t() | nil
        }

  @validate "validate"
  @validate_api "validate_api"
  @no_operation "the operation is behind a $ref in the document: fix it in the Document view"

  @doc """
  The fixes of `report` (`Drift.report/2` of `definition`, the saved
  side): one item per drifting fact, in the report's order. The live side
  has none.
  """
  @spec suggest(map(), map()) :: [item()]
  def suggest(definition, %{side: :saved} = report) do
    document = definition.document || %{}
    operation_ids = for row <- report.operations, id = row.operation.operation_id, do: id

    Enum.flat_map(report.operations, fn
      %{link: %{endpoint: %{} = endpoint}} = row ->
        case Enum.reject(row.facts, &(&1.status == :same)) do
          [] ->
            []

          facts ->
            # One walk of the chain per operation, whatever its facts.
            context = %{
              definition: definition,
              document: document,
              operation: row.operation,
              raw: raw_operation(document, row.operation),
              endpoint: endpoint,
              sides: Contract.chain_sides(row.link.chain),
              operation_ids: operation_ids
            }

            Enum.map(facts, &item(&1, context))
        end

      _not_implemented ->
        []
    end)
  end

  def suggest(_definition, _report), do: []

  @doc """
  The chosen options (`ids`) of `report` applied: `{:ok, plan}` with the
  definition's new `source` (nil when no definition option was chosen),
  each changed pipeline (`%{pipeline: stored, changed: map}`, the stored
  map with the options applied, atom keys), the ids `applied` and the ones
  `skipped`, each with its reason.
  """
  @spec plan(map(), map(), [String.t()]) :: {:ok, map()}
  def plan(definition, report, ids) do
    items = suggest(definition, report)
    options = for item <- items, option <- item.options, into: %{}, do: {option.id, option}
    chosen = Enum.uniq(ids)

    {found, missing} = Enum.split_with(chosen, &Map.has_key?(options, &1))
    picked = Enum.map(found, &Map.fetch!(options, &1))

    refusals =
      Map.merge(
        clashes(
          picked,
          &{&1.operation, &1.fact},
          fn _same -> true end,
          "both sides of the fact were chosen"
        ),
        clashes(
          picked,
          & &1.writes,
          &(length(Enum.uniq_by(&1, fn o -> o.value end)) > 1),
          "another chosen fix writes something else in the same place"
        )
      )

    {refused, applied} = Enum.split_with(picked, &Map.has_key?(refusals, &1.id))

    skipped =
      Enum.map(missing, &%{id: &1, reason: "it is no longer offered: the drift changed"}) ++
        Enum.map(refused, &%{id: &1.id, reason: Map.fetch!(refusals, &1.id)})

    {:ok,
     %{
       source: source(definition, Enum.filter(applied, &(&1.side == :definition))),
       pipelines: pipelines(Enum.filter(applied, &(&1.side == :pipeline))),
       applied: Enum.map(applied, & &1.id),
       skipped: skipped
     }}
  end

  # `%{id => reason}` for each option in a group of more than one (by
  # `key`, nil keys apart) that `clash?` says cannot go together.
  defp clashes(options, key, clash?, reason) do
    options
    |> Enum.group_by(key)
    |> Enum.reject(fn {group, _options} -> is_nil(group) end)
    |> Enum.filter(fn {_group, options} -> length(options) > 1 and clash?.(options) end)
    |> Enum.flat_map(fn {_group, options} -> options end)
    |> Map.new(&{&1.id, reason})
  end

  defp raw_operation(document, operation) do
    case get_in(document, ["paths", operation.path]) do
      %{"$ref" => _} -> nil
      %{} = item -> with(%{} = raw <- item[String.downcase(operation.method)], do: raw)
      _other -> nil
    end
  end

  # ---- Items --------------------------------------------------------------

  defp item(fact, context) do
    {options, suggested, reason} = options(fact.fact, fact, context)
    operation = context.operation

    options =
      Enum.map(options, fn option ->
        Map.merge(option, %{
          id: "#{operation.key}|#{fact.fact}|#{option.side}",
          operation: operation.key,
          fact: fact.fact,
          at: {operation.path, String.downcase(operation.method)}
        })
      end)

    %{
      operation: operation.key,
      fact: fact.fact,
      label: fact.label,
      options: options,
      suggested: if(Enum.any?(options, &(&1.side == suggested)), do: suggested),
      # Without the document's operation, that is the reason first.
      reason: if(options == [], do: if(context.raw, do: reason, else: @no_operation))
    }
  end

  # None when the document's operation is not there to edit. `writes`
  # and `value` name what a definition option makes unique across the
  # document (an operationId), so two operations cannot take the same.
  defp definition_option(context, title, detail \\ nil, edit, unique \\ {nil, nil}) do
    {writes, value} = unique

    if context.raw,
      do: %{
        side: :definition,
        title: title,
        detail: detail,
        manual: [],
        pipeline: nil,
        edit: edit,
        writes: writes,
        value: value
      }
  end

  # `writes` names the place in the pipeline the option sets and `value`
  # what it sets there: two operations sharing an endpoint may both offer
  # to set it, to the same value (applied once) or not (both refused).
  defp pipeline_option(pipeline, title, detail, edit, {place, value}),
    do: %{
      side: :pipeline,
      title: title,
      detail: detail,
      manual: [],
      pipeline: pipeline,
      edit: edit,
      writes: {pipeline.id, place},
      value: value
    }

  defp compact(options), do: Enum.reject(options, &is_nil/1)

  # What an option leaves to be done by hand after it is applied.
  defp with_manual(nil, _manual), do: nil
  defp with_manual(option, manual), do: %{option | manual: manual}

  # ---- Name and summary -------------------------------------------------------

  defp options(:name, fact, context) do
    endpoint = context.endpoint
    taken? = endpoint.name in context.operation_ids

    options =
      compact([
        unless taken? do
          definition_option(
            context,
            "Set the operationId to #{inspect(endpoint.name)}",
            nil,
            &Map.put(&1, "operationId", endpoint.name),
            {{:operation_id, endpoint.name}, context.operation.key}
          )
        end,
        pipeline_option(
          endpoint,
          "Rename pipeline #{endpoint.name} to #{inspect(fact.definition)}",
          "A Call step names the pipeline by its id, so callers keep working.",
          &Map.put(&1, :name, fact.definition),
          {:name, fact.definition}
        )
      ])

    {options, :definition, nil}
  end

  defp options(:summary, fact, context) do
    endpoint = context.endpoint

    options =
      compact([
        if fact.pipeline do
          definition_option(
            context,
            "Set the summary to the pipeline's description",
            &Map.put(&1, "summary", fact.pipeline)
          )
        end,
        pipeline_option(
          endpoint,
          "Set the description of pipeline #{endpoint.name} to the summary",
          nil,
          &Map.put(&1, :description, fact.definition),
          {:description, fact.definition}
        )
      ])

    {options, if(fact.pipeline, do: :definition, else: :pipeline), @no_operation}
  end

  # ---- Bodies ---------------------------------------------------------------

  defp options(:request_body, fact, context) do
    {side, owner} = context.sides.request

    definition =
      case side do
        {:contract, %{"by_status" => _}} ->
          nil

        {:contract, schema} ->
          if json_ref?(context.raw, "requestBody"),
            do: nil,
            else:
              definition_option(
                context,
                "Write the request body schema of #{whose(owner, context)} Validate JSON into the definition",
                &put_request_schema(&1, schema)
              )

        _other ->
          nil
      end

    pipeline = check_option(:request, side, owner, fact, context)
    options = compact([definition, pipeline])
    {options, body_suggestion(fact, side), body_reason(side, owner, context)}
  end

  defp options(:responses, fact, context) do
    {side, owner} = context.sides.response

    definition =
      case side do
        {:contract, %{"by_status" => by_status}} when map_size(by_status) > 0 ->
          definition_option(
            context,
            "Write the response schemas of #{whose(owner, context)} Validate JSON into the definition",
            "Statuses the step does not check keep the schemas the definition gives them.",
            &put_response_schemas(&1, by_status)
          )

        _other ->
          nil
      end

    pipeline = check_option(:response, side, owner, fact, context)
    options = compact([definition, pipeline])
    {options, body_suggestion(fact, side), body_reason(side, owner, context)}
  end

  # ---- Scopes ---------------------------------------------------------------

  defp options(:security, fact, context) do
    scopes = fact.pipeline || []

    option =
      case security_scheme(context) do
        {:ok, scheme} ->
          definition_option(
            context,
            "Set the scopes of #{scheme} to #{scope_text(scopes)}",
            "Written on the operation as its only security requirement.",
            &Map.put(&1, "security", [%{scheme => scopes}])
          )

        :error ->
          nil
      end

    {compact([option]), :definition,
     "the operation has no single security scheme to put the scopes on: " <>
       "edit its security in the Document view"}
  end

  # ---- Answers and parameters -------------------------------------------------

  defp options(:answers, %{findings: findings}, context) when is_map(findings) do
    uncovered = findings.uncovered |> Enum.group_by(& &1.status) |> Enum.sort()

    media_types =
      Enum.reject(findings.media_types, &json_ref?(context.raw, ["responses", elem(&1, 0)]))

    added = Enum.map(uncovered, &elem(&1, 0))

    title =
      [
        if(added != [], do: "add #{plural(added, "response")} #{Enum.join(added, ", ")}"),
        if(media_types != [],
          do:
            "add " <>
              Enum.map_join(media_types, ", ", fn {key, type} -> "#{type} to #{key}" end)
        )
      ]
      |> compact()
      |> Enum.join("; ")

    option =
      if title != "" do
        {detail, manual} = answers_detail(uncovered, media_types)

        context
        |> definition_option(
          upcase_first(title),
          detail,
          &(&1 |> add_responses(uncovered) |> add_media_types(media_types))
        )
        |> with_manual(manual)
      end

    {compact([option]), :definition,
     "the difference is in a body the definition's schema does not accept: " <>
       "change the schema or the Respond step by hand"}
  end

  defp options(:parameters, %{findings: %{undeclared: undeclared}}, context)
       when undeclared != [] do
    names = Enum.map_join(undeclared, ", ", &"#{&1.in} #{&1.name}")

    option =
      definition_option(
        context,
        "Declare #{names} in the definition",
        "Added to the operation as optional string parameters.",
        &add_parameters(&1, undeclared)
      )

    {compact([option]), :definition, @no_operation}
  end

  defp options(:path_params, _fact, _context) do
    {[], nil,
     "renaming a path's parameters renames them for every operation under it, and the " <>
       "pipeline's path decides what it matches: change one of them by hand"}
  end

  defp options(_other, _fact, _context), do: {[], nil, "this fact has no automatic fix"}

  # ---- Body helpers -----------------------------------------------------------

  defp whose(owner, %{endpoint: %{id: id}}) when is_map(owner) and owner.id != id,
    do: "pipeline #{owner.name}'s"

  defp whose(_owner, _context), do: "the pipeline's"

  defp body_suggestion(%{status: :pipeline_only}, _side), do: :definition
  defp body_suggestion(%{status: :differs}, {:contract, _schema}), do: :pipeline
  defp body_suggestion(_fact, _side), do: nil

  defp body_reason({:definition, other}, _owner, _context),
    do:
      "the Validate API definition step checks against API definition #{other}: change it by hand"

  defp body_reason({:not_contract, reason}, _owner, _context),
    do: "the pipeline's check is not a contract (#{reason}): change it by hand"

  defp body_reason({:contract, %{"by_status" => _}}, _owner, _context),
    do: "a Validate JSON in Before checks the request by status: change it by hand"

  defp body_reason({:contract, _schema}, owner, context),
    do: "the check is #{whose(owner, context)} and checks other operations too: change it by hand"

  defp body_reason(:none, _owner, _context), do: "nothing checks the body"

  # The endpoint's own Validate JSON replaced, or a check added where the
  # chain has none.
  defp check_option(direction, side, owner, fact, context) do
    endpoint = context.endpoint

    cond do
      is_nil(fact.definition) or not validate_api?() ->
        nil

      match?({:contract, _schema}, side) and own?(owner, endpoint) ->
        pipeline_option(
          endpoint,
          "Check the #{direction} body against this definition in pipeline #{endpoint.name}",
          "Its Validate JSON step becomes a Validate API definition step on " <>
            "#{context.definition.name} that checks the body alone; On mismatch and the " <>
            "To rows stay.",
          &replace_check(&1, direction, context.definition.name),
          {{:check, direction}, context.definition.name}
        )

      side == :none ->
        pipeline_option(
          endpoint,
          "Add a check of the #{direction} body against this definition to pipeline #{endpoint.name}",
          "A Validate API definition step at the start of #{section_name(direction)}. " <>
            "#{refused(direction)} that passes today will fail it.",
          &add_check(&1, direction, context.definition.name),
          {{:check, direction}, context.definition.name}
        )

      true ->
        nil
    end
  end

  defp own?(%{id: id}, %{id: id}), do: true
  defp own?(_owner, _endpoint), do: false

  defp section_name(:request), do: "Before"
  defp section_name(:response), do: "After"

  defp refused(:request), do: "A request"
  defp refused(:response), do: "A response"

  defp validate_api?, do: match?({:ok, _plugin}, StepKinds.fetch(@validate_api))

  defp json_ref?(nil, _key), do: true
  defp json_ref?(raw, keys), do: match?(%{"$ref" => _}, get_in(raw, List.wrap(keys)))

  # ---- Definition edits -------------------------------------------------------

  defp put_request_schema(operation, schema) do
    body = operation["requestBody"] || %{}

    Map.put(operation, "requestBody", Map.put(body, "content", put_json(body["content"], schema)))
  end

  defp put_response_schemas(operation, by_status) do
    responses = operation["responses"] || %{}

    responses =
      Enum.reduce(by_status, responses, fn {status, schema}, responses ->
        case responses[to_string(status)] do
          %{"$ref" => _} ->
            responses

          response ->
            response = response || %{"description" => description(status)}

            Map.put(
              responses,
              to_string(status),
              Map.put(response, "content", put_json(response["content"], schema))
            )
        end
      end)

    Map.put(operation, "responses", responses)
  end

  # The schema under the content's JSON media type, `application/json`
  # when it has none.
  defp put_json(content, schema) do
    content = if is_map(content), do: content, else: %{}

    type =
      content
      |> Map.keys()
      |> Enum.sort_by(&if(&1 == "application/json", do: 0, else: 1))
      |> Enum.find("application/json", &Operations.json_type?/1)

    media = if is_map(content[type]), do: content[type], else: %{}
    Map.put(content, type, Map.put(media, "schema", schema))
  end

  # What adding the answers writes, and what it leaves to be done by hand
  # (`manual`): each status with its description and the content types the
  # Respond steps name, without a schema; a body whose content type is not
  # a literal gets no content. `{detail, manual}`.
  defp answers_detail(uncovered, media_types) do
    statuses = Enum.map(uncovered, &elem(&1, 0))

    bodies =
      for {status, answers} <- uncovered, %{body?: true} = answer <- answers, do: {status, answer}

    typed? =
      media_types != [] or
        Enum.any?(bodies, fn {_status, answer} -> is_binary(answer.content_type) end)

    untyped =
      for {status, %{content_type: type}} <- bodies, not is_binary(type), uniq: true, do: status

    detail =
      cond do
        statuses == [] -> nil
        typed? -> "Writes #{responses(statuses)} with the content type the Respond step names."
        bodies == [] -> "Writes #{responses(statuses)} with no content: no step sends a body."
        true -> "Writes #{responses(statuses)}."
      end

    manual =
      compact([
        if(typed?, do: "Add a schema to the content: it is written without one."),
        if(untyped != [],
          do:
            "Describe the #{Enum.join(untyped, ", ")} response's content: the Respond step " <>
              "sends a body with no literal Content-Type, so none is written."
        )
      ])

    {detail, manual}
  end

  defp responses([status]), do: "the #{status} response (#{description(status)})"

  defp responses(statuses),
    do: "the responses " <> Enum.map_join(statuses, ", ", &"#{&1} (#{description(&1)})")

  defp add_responses(operation, []), do: operation

  defp add_responses(operation, uncovered) do
    responses =
      Enum.reduce(uncovered, operation["responses"] || %{}, fn {status, answers}, responses ->
        types =
          for %{body?: true, content_type: type} <- answers, is_binary(type), uniq: true, do: type

        response = %{"description" => description(status)}

        response =
          if types == [],
            do: response,
            else: Map.put(response, "content", Map.new(types, &{&1, %{}}))

        Map.put_new(responses, Integer.to_string(status), response)
      end)

    Map.put(operation, "responses", responses)
  end

  defp add_media_types(operation, media_types) do
    Enum.reduce(media_types, operation, fn {key, type}, operation ->
      update_in(operation, ["responses", key], fn response ->
        content = if is_map(response["content"]), do: response["content"], else: %{}
        Map.put(response, "content", Map.put_new(content, type, %{}))
      end)
    end)
  end

  defp add_parameters(operation, undeclared) do
    added =
      Enum.map(
        undeclared,
        &%{"name" => &1.name, "in" => &1.in, "schema" => %{"type" => "string"}}
      )

    Map.put(operation, "parameters", List.wrap(operation["parameters"]) ++ added)
  end

  defp description(status) when is_integer(status) do
    Status.reason_phrase(status)
  rescue
    ArgumentError -> "Status #{status}"
  end

  defp description(status) when is_binary(status) do
    case Integer.parse(status) do
      {number, ""} -> description(number)
      _range -> "Status #{status}"
    end
  end

  # The scheme the scopes go on: the operation's one requirement's one
  # scheme, else, with none, the document's only OAuth scheme.
  defp security_scheme(%{operation: operation, document: document}) do
    case operation.security do
      [%{} = requirement] when map_size(requirement) == 1 ->
        {:ok, requirement |> Map.keys() |> hd()}

      none when none in [nil, []] ->
        schemes = get_in(document, ["components", "securitySchemes"]) || %{}

        case for({name, %{"type" => t}} <- schemes, t in ["oauth2", "openIdConnect"], do: name) do
          [name] -> {:ok, name}
          _other -> :error
        end

      _other ->
        :error
    end
  end

  defp scope_text([]), do: "none"
  defp scope_text(scopes), do: Enum.join(scopes, ", ")

  # ---- Pipeline edits ---------------------------------------------------------

  defp replace_check(pipeline, :request, name) do
    case first_check(Map.get(pipeline, :before) || []) do
      nil -> update_steps(pipeline, :implementation, &replace_first_check(&1, :request, name))
      _index -> update_steps(pipeline, :before, &replace_first_check(&1, :request, name))
    end
  end

  defp replace_check(pipeline, :response, name),
    do: update_steps(pipeline, :after, &replace_first_check(&1, :response, name))

  defp add_check(pipeline, :request, name),
    do: update_steps(pipeline, :before, &[api_check(nil, :request, name, ids(pipeline)) | &1])

  defp add_check(pipeline, :response, name),
    do: update_steps(pipeline, :after, &[api_check(nil, :response, name, ids(pipeline)) | &1])

  defp update_steps(pipeline, key, fun),
    do: Map.put(pipeline, key, fun.(Map.get(pipeline, key) || []))

  defp replace_first_check(steps, direction, name) do
    case first_check(steps) do
      nil -> steps
      index -> List.update_at(steps, index, &api_check(&1, direction, name, MapSet.new()))
    end
  end

  # The first enabled top-level check: the contract, by `Contract`'s rule.
  defp first_check(steps) do
    Enum.find_index(steps, fn step ->
      not Node.disabled?(step) and Node.step_kind(step) in [@validate, @validate_api]
    end)
  end

  defp api_check(old, direction, name, taken) do
    carried = if old, do: Map.take(Node.settings(old), ["on_invalid", "targets"]), else: %{}

    # The body alone: each other check of the step's own side off. A
    # setting of the other side is refused, even false (ValidateApi.init/1).
    checks =
      if direction == :response,
        do: %{"status" => false, "headers" => false},
        else: %{"path" => false, "query" => false, "headers" => false}

    step = %{
      "id" => (old && Node.id(old)) || free_id("check-api-#{direction}", taken),
      "plugin" => @validate_api,
      "settings" => %{"api_definition" => name} |> Map.merge(checks) |> Map.merge(carried)
    }

    Enum.reduce(["description", "enabled", "on_error", "timeout_ms"], step, fn key, step ->
      case old && Map.get(old, key, Map.get(old, String.to_existing_atom(key))) do
        nil -> step
        value -> Map.put(step, key, value)
      end
    end)
  end

  defp ids(pipeline) do
    for key <- [:before, :implementation, :after, :on_error],
        node <- List.wrap(Map.get(pipeline, key)),
        id = is_map(node) && Node.id(node),
        is_binary(id),
        into: MapSet.new(),
        do: id
  end

  defp free_id(base, taken) do
    Stream.iterate(1, &(&1 + 1))
    |> Stream.map(&if(&1 == 1, do: base, else: "#{base}-#{&1}"))
    |> Enum.find(&(not MapSet.member?(taken, &1)))
  end

  # ---- Applying ---------------------------------------------------------------

  defp source(_definition, []), do: nil

  defp source(definition, options) do
    document = definition.document || %{}
    text = definition.source || YamlSource.write(document)

    options
    |> Enum.group_by(& &1.at)
    |> Enum.reduce({text, document}, fn {{path, method} = at, options}, {text, document} ->
      before = get_in(document, ["paths", path, method])
      later = Enum.reduce(options, before, fn option, operation -> option.edit.(operation) end)

      fields =
        for {key, value} <- later, Map.get(before, key) != value, into: %{}, do: {key, value}

      {SourceText.put_operation_fields(text, document, at, fields),
       put_in(document, ["paths", path, method], later)}
    end)
    |> elem(0)
  end

  # Two operations that set the same place to the same value set it once.
  defp pipelines(options) do
    options
    |> Enum.uniq_by(& &1.writes)
    |> Enum.group_by(& &1.pipeline.id)
    |> Enum.map(fn {_id, [first | _] = options} ->
      stored = first.pipeline
      start = if is_struct(stored), do: Map.from_struct(stored), else: stored
      %{pipeline: stored, changed: Enum.reduce(options, start, fn o, map -> o.edit.(map) end)}
    end)
  end

  # ---- Words ------------------------------------------------------------------

  defp plural([_one], noun), do: noun
  defp plural(_many, noun), do: noun <> "s"

  defp upcase_first(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest
end
