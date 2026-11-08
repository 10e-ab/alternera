defmodule AlterneraProxy.Testing.AssertionSuggestions do
  @moduledoc """
  What the flow's test sidebar offers when assertions are written, from data
  already at hand: nothing here runs anything, and it is pure.

  `data/1` takes the sources in order: the test's latest run, its recording
  (the input and the upstream's answer), then the exchange the flow previews.
  Each side of the exchange, request and response, comes from the first
  source that has it, and says which (`request_source`, `response_source`).

    * `suggestions/3`: assertions to add to a section with a click.
    * `prefill/2`: a new row filled with what was recorded.
    * `refill/3`: a tree after an edit, a changed field re-filled unless its
      value had been edited by hand.
    * `completions/1`: field names and values for the inputs, in the shape
      `AssertionBuilder` takes as `exchange_data`.
    * `spy_recorded/2`, `spy_completions/2`, `first_spy/3`: the same for a
      spy's Input and Output rows, from what the run saw at the step
      (`TestRun.Spy`). `data/1`'s `shown` passes each view through the
      tenant's redaction first, as the flow shows it.

  ## What is never offered

  A masked viewer gets no recorded value: `data/1` returns no sources. A
  value holding `[REDACTED]` or the mask is not suggested as an expected
  value, nor filled in; nor are the values of credential headers, whose names
  stay. Such a field keeps an empty value for the user to write.

  Candidates are capped at 50, bodies at 256 KB and JSON at 6 levels; a
  body that is not JSON offers no paths.
  """

  alias AlterneraProxy.DataMasker
  alias AlterneraProxy.Testing.Assertions.IgnoreFields
  alias AlterneraProxy.Testing.Assertions.StepRuns
  alias AlterneraProxy.Testing.Assertions.StepSpyAssertion

  @most 50
  @most_shown 5
  @most_output 3
  @most_input 2
  @spy_types ~w(step_input step_output)
  # What Input and Output show of a step, so Step result does not repeat it.
  @message_fields ~w(status bytes_in bytes_out)
  @most_body 256_000
  @deepest 6
  @redacted "[REDACTED"
  @mask "**********"
  @credentials ~w(authorization proxy-authorization cookie set-cookie x-api-key)
  @plain_headers ~w(date age server)

  @empty %{
    observed: nil,
    request: nil,
    response: nil,
    request_source: nil,
    response_source: nil,
    shown: nil
  }

  @type source :: :run | :recorded | :exchange
  @type suggestion :: %{label: String.t(), source: source(), assertion: map()}

  @doc """
  The sources gathered: `run` (a run's `observed`), `draft` (the test's
  draft), `exchange` (`%{status_code, response_headers, response_text_body}`,
  or nil), `masked`, and `shown`, a function a spy's view passes through
  before it is offered (the tenant's redaction).
  """
  @spec data(map()) :: map()
  def data(%{masked: true}), do: @empty

  def data(%{} = sources) do
    run = sources[:run]
    draft = sources[:draft] || %{}
    exchange = sources[:exchange]

    {request, request_source} =
      first([{run_request(run), :run}, {recorded_request(draft), :recorded}])

    {response, response_source} =
      first([
        {run_response(run), :run},
        {recorded_response(draft), :recorded},
        {exchange_response(exchange), :exchange}
      ])

    %{
      observed: run,
      request: request,
      response: response,
      request_source: request_source,
      response_source: response_source,
      shown: sources[:shown]
    }
  end

  defp first(candidates), do: Enum.find(candidates, {nil, nil}, &elem(&1, 0))

  defp run_request(%{upstream_request: %{} = sent}) do
    %{
      method: Map.get(sent, :method),
      url: Map.get(sent, :url),
      headers: Map.get(sent, :headers) || %{},
      body: Map.get(sent, :body)
    }
  end

  defp run_request(_run), do: nil

  defp recorded_request(%{"input" => %{} = input}) do
    %{
      method: input["method"],
      url: input["url"],
      headers: pairs(input["headers"]),
      body: input["body"]
    }
  end

  defp recorded_request(_draft), do: nil

  defp run_response(%{response: %{} = answer}) do
    %{
      status: Map.get(answer, :status),
      headers: Map.get(answer, :headers) || %{},
      body: Map.get(answer, :body)
    }
  end

  defp run_response(_run), do: nil

  defp recorded_response(%{"stubs" => stubs}) when is_list(stubs) do
    case Enum.find(stubs, &(&1["kind"] == "upstream")) do
      nil ->
        nil

      stub ->
        %{
          status: stub["status_code"],
          headers: pairs(stub["response_headers"] || stub["headers"]),
          body: stub["response_text_body"] || stub["body"]
        }
    end
  end

  defp recorded_response(_draft), do: nil

  defp exchange_response(%{} = exchange) do
    case Map.get(exchange, :status_code) do
      nil ->
        nil

      status ->
        %{
          status: status,
          headers: Map.get(exchange, :response_headers) || %{},
          body: Map.get(exchange, :response_text_body)
        }
    end
  end

  defp exchange_response(_exchange), do: nil

  defp pairs(%{} = headers), do: headers

  defp pairs(rows) when is_list(rows) do
    Map.new(rows, fn
      %{"name" => name, "value" => value} -> {name, value}
      %{"key" => key, "value" => value} -> {key, value}
      {name, value} -> {name, value}
      [name, value] -> {name, value}
      other -> {inspect(other), ""}
    end)
  end

  defp pairs(_none), do: %{}

  # ---- Suggestions -----------------------------------------------------------

  @doc "What to offer for a sidebar `section` (`FlowTestEditing.section/1`), not yet asserted."
  @spec suggestions(map(), map(), [map()]) :: [suggestion()]
  def suggestions(%{kind: :response}, data, existing) do
    data
    |> response_suggestions()
    |> fresh(existing)
  end

  def suggestions(%{kind: :step, upstream?: true} = section, data, existing) do
    [called(section, data) | request_suggestions(data)]
    |> Enum.reject(&is_nil/1)
    |> fresh(existing)
  end

  def suggestions(%{kind: :step} = section, data, existing) do
    (spy_suggestions(section, data) ++ [called(section, data) | result_suggestions(section, data)])
    |> Enum.reject(&is_nil/1)
    |> fresh(existing)
  end

  def suggestions(_section, _data, _existing), do: []

  defp fresh(suggestions, existing) do
    taken = MapSet.new(existing, &identity/1)

    suggestions
    |> Enum.reject(&(identity(&1.assertion) in taken))
    |> Enum.take(@most)
  end

  # What an assertion looks at: two on the same thing are the same suggestion.
  defp identity(assertion) do
    Map.take(assertion, ~w(type pipeline_id step_id field side part header_name path))
  end

  defp named(section) do
    named = %{"pipeline_id" => section.pipeline_id, "step_id" => section.step_id}
    if section[:upstream?], do: Map.put(named, "upstream", true), else: named
  end

  defp called(section, %{observed: nil} = data) do
    if section[:upstream?] and data.response, do: called_times(section, 1, data.response_source)
  end

  defp called(section, data) do
    called_times(section, StepRuns.calls(named(section), data.observed), :run)
  end

  defp called_times(section, 0, source) do
    assertion = named(section) |> Map.merge(%{"type" => "step_called", "operator" => "never"})
    %{label: "Not called", source: source, assertion: Map.put(assertion, "value", 0)}
  end

  defp called_times(section, count, source) do
    assertion =
      named(section)
      |> Map.merge(%{"type" => "step_called", "operator" => "exactly", "value" => count})

    %{label: "Called exactly #{count}", source: source, assertion: assertion}
  end

  # ---- A spy ----------------------------------------------------------------

  defp spy_suggestions(section, data) do
    spies = spies(section, data)

    Enum.take(Enum.flat_map(spies, &spy_offers(section, "step_output", &1)), @most_output) ++
      Enum.take(Enum.flat_map(spies, &spy_offers(section, "step_input", &1)), @most_input)
  end

  defp spies(section, data), do: section |> named() |> spied(data)

  defp spied(_config, %{observed: nil}), do: []

  defp spied(config, %{observed: observed} = data) do
    config
    |> StepRuns.spies(observed)
    |> Enum.map(fn spy ->
      %{spy | input: shown(spy.input, data), output: shown(spy.output, data)}
    end)
  end

  defp shown(view, %{shown: shown}) when is_function(shown, 1), do: shown.(view)
  defp shown(view, _data), do: view

  # What the step changed comes first: that is what a spy is for. A body
  # offers its JSON paths; a head, or a body that is not JSON, its status and
  # the headers that changed.
  defp spy_offers(section, type, spy) do
    {view, other} =
      if type == "step_input", do: {spy.input, spy.output}, else: {spy.output, spy.input}

    case body_offers(view, other) do
      [] -> head_offers(view, other)
      offers -> offers
    end
    |> Enum.map(&spy_suggestion(section, type, spy, &1))
  end

  defp body_offers(view, other) do
    theirs = Map.new(json_leaves(other[:body]))

    view[:body]
    |> json_leaves()
    |> Enum.filter(fn {_path, value} -> usable?(value) end)
    |> Enum.sort_by(fn {path, value} -> Map.get(theirs, path) == value end)
    |> Enum.map(fn {path, value} ->
      %{"part" => "json", "path" => path, "value" => to_string(value)}
    end)
  end

  defp head_offers(view, other) do
    status =
      if view[:status] != nil,
        do: [%{"part" => "status", "value" => to_string(view.status)}],
        else: []

    headers =
      (view[:headers] || %{})
      |> shown_headers()
      |> Enum.reject(fn {name, value} -> (other[:headers] || %{})[name] == value end)
      |> Enum.map(fn {name, value} ->
        %{"part" => "header", "header_name" => name, "value" => value}
      end)

    case status ++ headers do
      [] -> if view[:url], do: [%{"part" => "url", "value" => view.url}], else: []
      offers -> offers
    end
  end

  defp spy_suggestion(section, type, spy, offer) do
    row =
      named(section)
      |> Map.merge(%{
        "type" => type,
        "operator" => "equals",
        "side" => to_string(spy.side),
        "path" => "",
        "header_name" => ""
      })
      |> Map.merge(offer)

    %{label: spy_label(row), source: :run, assertion: row}
  end

  defp spy_label(row) do
    word = if row["type"] == "step_input", do: "Input", else: "Output"
    "#{word} #{spy_part(row)} equals #{short(row["value"])}"
  end

  defp spy_part(%{"part" => "json", "path" => path}), do: path
  defp spy_part(%{"part" => "header", "header_name" => name}), do: name
  defp spy_part(%{"part" => part}), do: part

  @doc """
  What the row's side and part held in the latest run, when it may be shown:
  nil with no run, for a masked viewer, a credential header or a redacted
  value.
  """
  @spec spy_recorded(map(), map()) :: String.t() | nil
  def spy_recorded(row, data), do: recorded_in(row, spy_views(row, data))

  defp recorded_in(row, views) do
    if row["part"] == "header" and
         String.downcase(row["header_name"] || "") in @credentials do
      nil
    else
      views
      |> Enum.find_value(&StepSpyAssertion.read(&1, row))
      |> safe()
    end
  end

  @doc """
  What a spy row expected against what the latest run gave, for a diff, and
  the paths a whole-body row can still ignore: `%{expected, actual, paths}`.
  Nil when the row states no whole value, there is nothing to show this
  viewer (see `spy_recorded/2`) or the two agree.
  """
  @spec spy_mismatch(map(), map()) ::
          %{expected: String.t(), actual: String.t(), paths: [String.t()]} | nil
  def spy_mismatch(row, data), do: mismatch_in(row, spy_views(row, data))

  @doc """
  `spy_mismatch/2` for a row of the Response section too: a response row
  reads the same parts of the run's answer, never of a recording, which is
  not what the row failed against.
  """
  @spec mismatch(map(), map()) ::
          %{expected: String.t(), actual: String.t(), paths: [String.t()]} | nil
  def mismatch(%{"type" => type} = row, data) when type in ["step_input", "step_output"],
    do: spy_mismatch(row, data)

  def mismatch(%{"type" => "response_body"} = row, data),
    do: response_mismatch(Map.put(row, "part", "body"), data)

  def mismatch(%{"type" => "response_header"} = row, data),
    do: response_mismatch(Map.put(row, "part", "header"), data)

  def mismatch(%{"type" => "status_code"} = row, data),
    do: response_mismatch(Map.put(row, "part", "status"), data)

  def mismatch(_row, _data), do: nil

  defp response_mismatch(row, %{response_source: :run, response: %{} = response} = data),
    do: mismatch_in(row, [shown(response, data)])

  defp response_mismatch(_row, _data), do: nil

  defp mismatch_in(row, views) do
    with true <- StepSpyAssertion.exact?(row),
         recorded when not is_nil(recorded) <- recorded_in(row, views),
         actual when not is_nil(actual) <- compared_in(row, views),
         expected when expected != actual <- StepSpyAssertion.expected(row) do
      %{expected: expected, actual: actual, paths: ignorable_paths(row, expected, actual)}
    else
      _nothing_to_show -> nil
    end
  end

  defp compared_in(row, views) do
    views
    |> Enum.find_value(&StepSpyAssertion.compared(&1, row))
    |> safe()
  end

  defp ignorable_paths(%{"part" => "body", "operator" => "equals"} = row, expected, actual) do
    IgnoreFields.suggest(expected, actual) -- IgnoreFields.parse(row["ignore_fields"])
  end

  defp ignorable_paths(_row, _expected, _actual), do: []

  @doc "A spy's view as shown to one who may see recorded values."
  @spec redacted(map(), String.t()) :: map()
  def redacted(view, tenant_id) do
    view
    |> Map.update(:headers, %{}, &DataMasker.shown_headers(&1, tenant_id, :unmasked))
    |> Map.update(:body, nil, &DataMasker.shown_body(&1, tenant_id, :unmasked))
  end

  @doc "What a spy row's inputs complete from: `%{paths, header_names, values}`."
  @spec spy_completions(map(), map()) :: map()
  def spy_completions(row, data) do
    views = spy_views(row, data)

    %{
      paths:
        views |> Enum.flat_map(&json_leaves(&1[:body])) |> Enum.map(&elem(&1, 0)) |> Enum.uniq(),
      header_names: views |> Enum.flat_map(&Map.keys(&1[:headers] || %{})) |> Enum.uniq(),
      values: List.wrap(spy_recorded(row, data))
    }
  end

  defp spy_views(row, data) do
    direction = if row["type"] == "step_input", do: :input, else: :output

    for spy <- spied(row, data), to_string(spy.side) == row["side"] do
      Map.get(spy, direction)
    end
  end

  @doc "A new spy row pointed at what the step's latest run shows first."
  @spec first_spy(map(), map(), map()) :: map()
  def first_spy(row, section, data) do
    case spies(section, data) do
      [] ->
        row

      [spy | _rest] = all ->
        offer =
          all
          |> Enum.flat_map(&spy_offers(section, row["type"], &1))
          |> List.first()

        Map.merge(row, if(offer, do: pointed(offer), else: %{"side" => to_string(spy.side)}))
    end
  end

  defp pointed(offer), do: Map.take(offer.assertion, ~w(side part path header_name))

  # ---- A step's result ---------------------------------------------------------

  defp result_suggestions(section, data) do
    section
    |> fields(data)
    |> Enum.take(@most_shown)
    |> Enum.map(fn field ->
      %{
        label: "#{field.label}: #{short(field.value)}",
        source: :run,
        assertion:
          named(section)
          |> Map.merge(%{
            "type" => "step_summary",
            "operator" => "equals",
            "field" => field.field,
            "value" => field.value
          })
      }
    end)
  end

  defp request_suggestions(%{request: nil}), do: []

  defp request_suggestions(%{request: request, request_source: source}) do
    url =
      offer("request_url", %{"operator" => "equals", "value" => request.url}, "URL", source)

    method =
      offer(
        "request_method",
        %{"operator" => "equals", "value" => request.method},
        "Method",
        source
      )

    headers =
      request.headers
      |> shown_headers()
      |> Enum.map(fn {name, value} ->
        offer(
          "request_header",
          %{"operator" => "equals", "header_name" => name, "value" => value},
          name,
          source
        )
      end)

    Enum.reject([url, method | headers], &is_nil/1)
  end

  defp response_suggestions(%{response: nil}), do: []

  defp response_suggestions(%{response: response, response_source: source}) do
    status =
      offer(
        "status_code",
        %{"operator" => "equals", "value" => to_string(response.status)},
        "Status",
        source
      )

    headers =
      response.headers
      |> shown_headers()
      |> Enum.map(fn {name, value} ->
        offer(
          "response_header",
          %{"operator" => "equals", "header_name" => name, "value" => value},
          name,
          source
        )
      end)

    body =
      response.body
      |> json_leaves()
      |> Enum.filter(fn {path, _value} -> path |> String.split(".") |> length() == 2 end)
      |> Enum.take(@most_shown)
      |> Enum.map(fn {path, value} ->
        offer(
          "response_body",
          %{"operator" => "json_path_equals", "path" => path, "value" => to_string(value)},
          path,
          source
        )
      end)

    Enum.reject([status | headers] ++ body, &is_nil/1)
  end

  defp offer(type, fields, name, source) do
    value = fields["value"]

    if usable?(value) do
      %{
        label: "#{name}: #{short(value)}",
        source: source,
        assertion: Map.put(fields, "type", type)
      }
    end
  end

  # The headers worth a suggestion: content-type first, no credentials and
  # none that change on every call.
  defp shown_headers(headers) do
    headers
    |> Enum.map(fn {name, value} -> {to_string(name), value} end)
    |> Enum.reject(fn {name, value} ->
      String.downcase(name) in (@credentials ++ @plain_headers) or not usable?(value)
    end)
    |> Enum.sort_by(fn {name, _value} -> {String.downcase(name) != "content-type", name} end)
    |> Enum.take(@most_shown)
    |> Enum.map(fn {name, value} -> {name, header_text(value)} end)
  end

  defp header_text(values) when is_list(values), do: Enum.join(values, ", ")
  defp header_text(value), do: to_string(value)

  defp short(value) do
    text = to_string(value)
    if String.length(text) > 40, do: String.slice(text, 0, 40) <> "…", else: text
  end

  @doc "`value` as something safe to offer: not empty, redacted or masked."
  @spec usable?(term()) :: boolean()
  def usable?(nil), do: false
  def usable?(""), do: false
  def usable?(values) when is_list(values), do: Enum.all?(values, &usable?/1)

  def usable?(value) when is_binary(value),
    do: not String.contains?(value, [@redacted, @mask])

  def usable?(value), do: is_number(value) or is_boolean(value)

  @doc "What a step recorded (`StepRuns.fields/2`) in the run, without what may not be offered."
  @spec fields(map(), map()) :: [map()]
  def fields(section, %{observed: observed}) when is_map(observed) do
    section
    |> named()
    |> StepRuns.fields(observed)
    |> Enum.filter(&usable?(&1.value))
    |> Enum.reject(&message_field?(section, &1))
  end

  def fields(_section, _data), do: []

  # A Request step's status is its call's, which its Input and Output do not
  # hold; any other step's is the message's.
  defp message_field?(%{plugin: "request"}, _field), do: false
  defp message_field?(_section, field), do: field.field in @message_fields

  # ---- Prefill ---------------------------------------------------------------

  @doc "`assertion` with its value as recorded, when there is one to offer."
  @spec prefill(map(), map()) :: map()
  def prefill(assertion, data) do
    case recorded(assertion, data) do
      nil -> assertion
      value -> Map.put(assertion, "value", value)
    end
  end

  defp recorded(%{"operator" => operator}, _data)
       when operator in ["exists", "not_exists", "never", "matches_regex", "json_schema"],
       do: nil

  defp recorded(%{"type" => "status_code"}, %{response: %{status: status}}) when status != nil,
    do: to_string(status)

  defp recorded(%{"type" => "request_method"}, %{request: %{method: method}}), do: safe(method)
  defp recorded(%{"type" => "request_url"}, %{request: %{url: url}}), do: safe(url)

  defp recorded(%{"type" => "request_header", "header_name" => name}, %{request: %{} = request}),
    do: header(request.headers, name)

  defp recorded(%{"type" => "response_header", "header_name" => name}, %{response: %{} = answer}),
    do: header(answer.headers, name)

  defp recorded(
         %{"type" => "response_body", "operator" => "json_path_equals", "path" => path},
         %{response: %{} = answer}
       ) do
    case List.keyfind(json_leaves(answer.body), path, 0) do
      {_path, value} -> value |> to_string() |> safe()
      nil -> nil
    end
  end

  # Body equals starts as the whole body recorded, as the Tests editor does
  # (`TestsLive.Editor`'s defaults for a body row): as it was, byte for byte,
  # since equals compares it so unless Normalize JSON is ticked.
  defp recorded(%{"type" => "response_body", "operator" => "equals"}, %{response: %{} = answer}),
    do: whole_body(answer.body)

  defp recorded(%{"type" => "request_body", "operator" => "equals"}, %{request: %{} = request}),
    do: whole_body(request.body)

  defp recorded(%{"type" => "step_called"} = assertion, %{observed: %{} = observed}),
    do: StepRuns.calls(assertion, observed)

  defp recorded(%{"type" => type} = assertion, data) when type in @spy_types,
    do: spy_recorded(assertion, data)

  defp recorded(%{"type" => "step_summary", "field" => field} = assertion, %{observed: %{} = run}) do
    assertion
    |> StepRuns.fields(run)
    |> Enum.find_value(&if(&1.field == field and usable?(&1.value), do: &1.value))
  end

  defp recorded(_assertion, _data), do: nil

  defp safe(value), do: if(usable?(value), do: value)

  defp whole_body(body) when is_binary(body) and byte_size(body) <= @most_body, do: safe(body)
  defp whole_body(_body), do: nil

  defp header(_headers, name) when name in [nil, ""], do: nil

  defp header(headers, name) do
    wanted = String.downcase(name)

    if wanted not in @credentials do
      Enum.find_value(headers, fn {key, value} ->
        if String.downcase(to_string(key)) == wanted and usable?(value), do: header_text(value)
      end)
    end
  end

  @doc """
  `new`, an expectations tree after an edit of `old`: a row added is filled,
  and a row whose field changed is filled again unless its value was edited
  by hand (it differed from what was recorded for its old field).
  """
  @spec refill(map(), map(), map()) :: map()
  def refill(new, old, data) do
    before = old |> flatten() |> Map.new(&{&1["id"], &1})
    walk(new, before, data)
  end

  defp walk(%{} = group, before, data) do
    group
    |> Map.update("assertions", [], fn rows ->
      Enum.map(List.wrap(rows), &refill_row(&1, Map.get(before, &1["id"]), data))
    end)
    |> Map.update("groups", [], fn groups ->
      Enum.map(List.wrap(groups), &walk(&1, before, data))
    end)
  end

  defp refill_row(row, nil, data), do: prefill(row, data)

  defp refill_row(row, old, data) do
    if identity(row) != identity(old) and untouched?(old, data),
      do: prefill(row, data),
      else: row
  end

  defp untouched?(old, data) do
    old["value"] in [nil, ""] or prefill(old, data)["value"] == old["value"]
  end

  defp flatten(%{} = group) do
    List.wrap(group["assertions"]) ++
      Enum.flat_map(List.wrap(group["groups"]), &flatten/1)
  end

  defp flatten(_none), do: []

  # ---- Completions -----------------------------------------------------------

  @doc "Names and values for the assertion inputs, as `AssertionBuilder`'s `exchange_data`."
  @spec completions(map()) :: map()
  def completions(data) do
    request = data.request || %{headers: %{}, body: nil, url: nil, method: nil}
    response = data.response || %{headers: %{}, body: nil, status: nil}
    request_leaves = json_leaves(request.body)
    response_leaves = json_leaves(response.body)

    %{
      # Names and values to offer; these rows are not evaluated live.
      suggest_only: true,
      request_header_names: names(request.headers),
      response_header_names: names(response.headers),
      request_header_values: header_values(request.headers),
      response_header_values: header_values(response.headers),
      query_param_names: query_names(request.url),
      request_body_paths: body_paths(request_leaves),
      response_body_paths: body_paths(response_leaves),
      request_urls: offered([request.url]),
      status_codes: offered([response.status && to_string(response.status)])
    }
  end

  defp names(headers) do
    headers |> Enum.map(fn {name, _value} -> to_string(name) end) |> Enum.take(@most)
  end

  defp header_values(headers) do
    Map.new(headers, fn {name, value} ->
      lower = name |> to_string() |> String.downcase()
      {to_string(name), offered([if(lower not in @credentials, do: header_text(value))])}
    end)
  end

  defp offered(values), do: Enum.filter(values, &usable?/1)

  defp query_names(url) when is_binary(url) do
    case URI.parse(url).query do
      nil -> []
      query -> query |> URI.query_decoder() |> Enum.map(&elem(&1, 0)) |> Enum.take(@most)
    end
  end

  defp query_names(_url), do: []

  defp body_paths(leaves) do
    %{
      jsonpath: Enum.map(leaves, &elem(&1, 0)),
      ignore: Enum.map(leaves, fn {path, _value} -> String.trim_leading(path, "$.") end),
      values: Map.new(leaves, fn {path, value} -> {path, offered([to_string(value)])} end)
    }
  end

  # A JSON body's plain values by path, `$.a.b`, bounded.
  @doc false
  @spec json_leaves(term()) :: [{String.t(), term()}]
  def json_leaves(body) when is_binary(body) and byte_size(body) <= @most_body do
    case Jason.decode(body) do
      {:ok, decoded} -> decoded |> leaves("$", 0) |> Enum.take(@most)
      {:error, _not_json} -> []
    end
  end

  def json_leaves(_body), do: []

  defp leaves(_value, _path, depth) when depth > @deepest, do: []

  defp leaves(%{} = map, path, depth) do
    Enum.flat_map(map, fn {key, value} -> leaves(value, "#{path}.#{key}", depth + 1) end)
  end

  defp leaves(list, _path, _depth) when is_list(list), do: []
  defp leaves(nil, _path, _depth), do: []
  defp leaves(value, path, _depth), do: [{path, value}]
end
