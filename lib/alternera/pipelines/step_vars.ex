defmodule Alternera.Pipelines.StepVars do
  @moduledoc """
  The variables a step leaves (`vars` on its outcome, `Pipelines.Runner`)
  as they are recorded and as they are shown, and its outputs (`outputs`,
  `Plugin.StepOutputs`), cut like variables (`cut/1`) and recorded with
  their `headers` output redacted as headers.

  A variable is named like a header and treated like one: the tenant's
  header redaction (`Alternera.DataRedactor`) applies to its name when
  the pipeline execution is recorded (`redact_summary/3`), and its header
  masking when it is shown (`shown/4`), the whole value either way, not
  fields inside it.

  A variable a step wrote from a header (a Request step's To row
  `headers · etag`, or all its headers, a Set row, a Transform whose source
  is a header) is a header as well: the step's
  summary marks it (`header_vars`, variable name to the header's
  lower-case name, `"*"` for all of them), and the header's own rules
  apply to its value too, key by key in every object at any depth for all
  of them (`header_marks/1`). A context name is marked as
  `context.<name>` and an outer pipeline parameter as `outer.<name>`
  (`Location.mark_key/1`, `context_marks/1`, `outer_marks/1`). A step's outputs carry marks
  of their own (`header_outputs`, `output_marks/1`). The marks are collected across everything a record
  or a view holds, since a variable outlives the step and the pipeline
  that wrote it.

  A variable a Store step wrote from a store marked secret (spec 062,
  `Pipelines.StoreConfig`) carries the mark `"$secret"` instead of a
  header name: its value is recorded and shown as `#{"[secret store value]"}`
  whatever the tenant's rules, and so is the `value` output of a step
  whose summary says `secret_outputs: true`.

  `redact_summary/3` also redacts the query of every URL a step's summary
  names (a Request step's `calls`, `DataRedactor.redact_url_queries/2`),
  as the recording redacts the exchange's own URL.
  """

  alias Alternera.DataMasker
  alias Alternera.DataRedactor

  @phases [:response, :request_body, :response_body]
  @secret_mark Alternera.Plugin.Provisional.Store.secret_mark()
  @secret_value Alternera.Plugin.Provisional.SecretReads.placeholder()
  @outer_key Alternera.Plugin.Location.outer_key()

  @doc "The mark a Store step puts on a variable it wrote from a secret store."
  @spec secret_mark() :: String.t()
  def secret_mark, do: @secret_mark

  @doc "What a value from a secret store is recorded and shown as."
  @spec secret_placeholder() :: String.t()
  def secret_placeholder, do: @secret_value

  @doc """
  The header marks in `term` (summaries, outcomes, lists of them): every
  `header_vars` map found at any depth, merged.
  """
  @spec header_marks(term()) :: %{String.t() => String.t()}
  def header_marks(term), do: collect_marks(term, %{})

  defp collect_marks(%_{} = _struct, acc), do: acc

  defp collect_marks(%{} = map, acc) do
    acc =
      case Map.get(map, :header_vars) || Map.get(map, "header_vars") do
        %{} = marks ->
          Map.merge(acc, Map.new(marks, fn {k, v} -> {to_string(k), to_string(v)} end))

        _none ->
          acc
      end

    Enum.reduce(map, acc, fn {_key, value}, acc -> collect_marks(value, acc) end)
  end

  defp collect_marks(list, acc) when is_list(list), do: Enum.reduce(list, acc, &collect_marks/2)
  defp collect_marks(_other, acc), do: acc

  @doc """
  An execution summary with the variables of every step entry, and of each
  later phase's entry under it, redacted for `tenant_id`, and the query of
  every URL in a step's summary. `marks` are the header marks to apply
  (`header_marks/1`); by default the summary's own.
  """
  @spec redact_summary(map(), Alternera.DataRedactor.scope(), map() | nil) :: map()
  def redact_summary(summary, tenant_id, marks \\ nil)

  def redact_summary(%{steps: steps} = summary, tenant_id, marks) when is_list(steps) do
    marks = marks || header_marks(summary)

    %{summary | steps: Enum.map(steps, &redact_entry(&1, tenant_id, marks))}
    |> redact_error(tenant_id, marks)
    |> update_present(:called_by, &redact_called_by(&1, tenant_id, marks))
  end

  def redact_summary(summary, _tenant_id, _marks), do: summary

  @doc """
  A stored execution summary (string keys, or atom keys before it is
  stored) as a reader under `scope` (`Alternera.MaskingAccess.scope/3`) is
  given it: every value `redact_summary/3` would redact at recording,
  masked by the tenant's masking lists instead, and unchanged for
  `:unmasked`. For an answer that hands the summary over whole, as the MCP
  tools do; a view masks each value where it draws it (`shown/4`,
  `shown_change/5`).
  """
  @spec mask_summary(map() | nil, DataMasker.scope()) :: map() | nil
  def mask_summary(summary, :unmasked), do: summary
  def mask_summary(nil, _scope), do: nil

  def mask_summary(%{} = summary, scope) do
    rules = {:mask, scope}
    marks = header_marks(summary)

    summary
    |> update_list(:steps, &redact_entry(&1, rules, marks))
    |> redact_error(rules, marks)
    |> update_present(:called_by, &redact_called_by(&1, rules, marks))
  end

  # A call step's entry holds the called pipeline's entries (`calls`), and a
  # later phase's entry may too: their variables are redacted alike.
  defp redact_entry(%{} = entry, tenant_id, marks) do
    entry =
      entry
      |> redact_vars(tenant_id, marks)
      |> redact_inputs(tenant_id, marks)
      |> redact_context(tenant_id, marks)
      |> redact_call_at({:call_request, :call_context}, tenant_id, marks)
      |> redact_outputs(tenant_id)
      |> redact_error(tenant_id, marks)
      |> redact_calls(tenant_id, marks)
      |> redact_summary_urls(tenant_id)
      |> redact_changes(tenant_id, marks)

    Enum.reduce(@phases, entry, fn phase, acc ->
      update_present(acc, phase, fn phase_entry ->
        phase_entry
        |> redact_vars(tenant_id, marks)
        |> redact_outputs(tenant_id)
        |> redact_calls(tenant_id, marks)
      end)
    end)
  end

  defp redact_entry(entry, _tenant_id, _marks), do: entry

  # A step's Changes record (`Pipelines.Runner`): each value redacted as its
  # location's kind is, a header by its name, a query parameter by its name,
  # a URL's query by the tenant's query parameters, a variable as a
  # variable (its header mark included).
  defp redact_changes(entry, tenant_id, marks),
    do: update_list(entry, :written, &redact_change(&1, tenant_id, marks))

  defp redact_change(%{} = change, tenant_id, marks) do
    at = Map.get(change, held_key(change, :at))
    redact = &redact_change_value(&1, at, tenant_id, marks)

    change
    |> update_present_value(:old, redact)
    |> update_present_value(:new, redact)
  end

  defp redact_change(change, _tenant_id, _marks), do: change

  defp redact_change_value(value, %{"in" => kind, "name" => name}, tenant_id, _marks)
       when kind in ["request_headers", "response_headers"] and is_binary(name),
       do: Map.fetch!(hide_headers(%{name => value}, tenant_id), name)

  defp redact_change_value(value, %{"in" => "query", "name" => name}, tenant_id, _marks)
       when is_binary(name),
       do: Map.fetch!(hide_query_params(%{name => value}, tenant_id), name)

  defp redact_change_value(value, %{"in" => "url", "name" => "query"}, tenant_id, _marks)
       when is_binary(value) do
    "http://x/?"
    |> Kernel.<>(value)
    |> hide_url_query(tenant_id)
    |> String.split("?", parts: 2)
    |> List.last()
  end

  defp redact_change_value(value, %{"in" => "url"} = at, tenant_id, _marks)
       when is_binary(value) and not is_map_key(at, "name"),
       do: hide_url_query(value, tenant_id)

  defp redact_change_value(value, %{"in" => "vars", "name" => name}, tenant_id, marks),
    do: Map.fetch!(redact_vars_map(%{name => value}, tenant_id, marks), name)

  # A context name and an Outer pipeline parameter by their own marks, as
  # the entry's `context` and the views do (`context_marks/1`,
  # `outer_marks/1`).
  defp redact_change_value(value, %{"in" => "context", "name" => name}, tenant_id, marks),
    do: Map.fetch!(redact_vars_map(%{name => value}, tenant_id, context_marks(marks)), name)

  defp redact_change_value(value, %{"in" => "outer", "name" => name}, tenant_id, marks),
    do: Map.fetch!(redact_vars_map(%{name => value}, tenant_id, outer_marks(marks)), name)

  defp redact_change_value(value, _at, _tenant_id, _marks), do: value

  defp redact_calls(entry, tenant_id, marks),
    do: update_list(entry, :calls, &redact_entry(&1, tenant_id, marks))

  defp redact_vars(entry, tenant_id, marks),
    do: update_present(entry, :vars, &redact_vars_map(&1, tenant_id, marks))

  # The inputs a Call step gave the pipeline it called (spec 059): values
  # like variables, redacted alike.
  defp redact_inputs(entry, tenant_id, marks),
    do: update_present(entry, :inputs, &redact_vars_map(&1, tenant_id, marks))

  # The context a step wrote (spec 063 C13): values like variables,
  # redacted alike, by the context names' own marks.
  defp redact_context(entry, tenant_id, marks),
    do: update_present(entry, :context, &redact_vars_map(&1, tenant_id, context_marks(marks)))

  # A called pipeline's row (`CalledExecutions`): the inputs it was given
  # as a Call step's, the request and context it found as that step's.
  defp redact_called_by(called_by, tenant_id, marks) do
    called_by
    |> redact_inputs(tenant_id, marks)
    |> redact_call_at({:request, :context}, tenant_id, marks)
  end

  # The request and context a call found (`Runner`'s `call_at/2`): the
  # headers as headers, the URL's query as a URL's, the context as context.
  defp redact_call_at(entry, {request_key, context_key}, tenant_id, marks) do
    entry
    |> update_present(request_key, fn request ->
      request
      |> update_present(:headers, &hide_headers(&1, tenant_id))
      |> update_present_value(:url, &hide_url_query(&1, tenant_id))
    end)
    |> update_present(context_key, &redact_vars_map(&1, tenant_id, context_marks(marks)))
  end

  # A step's outputs (`Plugin.StepOutputs`): its `headers` are headers,
  # each redacted by its own name, and its `body` is a body, redacted by the
  # tenant's body patterns as the exchange's own is (a cut one in its head);
  # the other outputs are values, not headers, whatever they are called.
  defp redact_outputs(entry, tenant_id) do
    update_present(entry, :outputs, fn outputs ->
      entry
      |> output_marks()
      |> Enum.reduce(secret_outputs(outputs, entry), fn {name, mark}, acc ->
        update_present_value(acc, name, &redact_marked(&1, mark, tenant_id))
      end)
      |> update_present_value("headers", &redact_output_headers(&1, tenant_id))
      |> update_present_value("body", &redact_output_body(&1, tenant_id))
    end)
  end

  @doc """
  A step's entry (an outcome as the runner leaves it) with its `outputs`
  redacted for `tenant_id` as a record keeps them: a `secret_outputs`
  step's `value` as the placeholder, a marked output (`output_marks/1`) by
  the header it came from, `headers` as headers and `body` as a body. For
  an outcome shown without being recorded (`Pipelines.Preview.mask/3`).
  """
  @spec redact_entry_outputs(map(), Alternera.DataRedactor.scope()) :: map()
  def redact_entry_outputs(entry, tenant_id), do: redact_outputs(entry, tenant_id)

  @doc """
  The marks a step's summary puts on its outputs (`header_outputs`, output
  name to the header's lower-case name or `"*"`, as `header_vars` marks
  variables): a Transform whose source is a header leaves that header in
  its `body` output.
  """
  @spec output_marks(term()) :: %{String.t() => String.t()}
  def output_marks(%{} = entry) do
    summary = Map.get(entry, :summary) || Map.get(entry, "summary")

    case is_map(summary) &&
           (Map.get(summary, :header_outputs) || Map.get(summary, "header_outputs")) do
      %{} = marks -> Map.new(marks, fn {name, mark} -> {to_string(name), to_string(mark)} end)
      _none -> %{}
    end
  end

  def output_marks(_entry), do: %{}

  defp secret_outputs(outputs, entry) do
    with %{} = summary <- Map.get(entry, held_key(entry, :summary)),
         true <- Map.get(summary, held_key(summary, :secret_outputs)) do
      update_present_value(outputs, "value", fn _value -> @secret_value end)
    else
      _not_secret -> outputs
    end
  end

  # A summary built by the runner has atom keys, one read back from the
  # database string keys (`mask_summary/2`).
  defp held_key(map, key) when is_atom(key) do
    if is_map_key(map, key), do: key, else: Atom.to_string(key)
  end

  defp held_key(_map, key), do: key

  defp update_list(map, key, fun) do
    key = held_key(map, key)

    case Map.get(map, key) do
      list when is_list(list) -> Map.put(map, key, Enum.map(list, fun))
      _ -> map
    end
  end

  defp update_present_value(map, key, fun) do
    key = held_key(map, key)

    case Map.fetch(map, key) do
      {:ok, value} when not is_nil(value) -> Map.put(map, key, fun.(value))
      _absent -> map
    end
  end

  defp redact_output_headers(%{} = headers, tenant_id),
    do: hide_headers(headers, tenant_id)

  defp redact_output_headers(headers, _tenant_id), do: headers

  defp redact_output_body(body, tenant_id) do
    if cut?(body),
      do: Map.put(body, "head", hide_body(body["head"], tenant_id)),
      else: redact_error_body(body, tenant_id)
  end

  # What a failed step's To rows selected (`Runner.Error`'s `outputs`) is
  # keyed like the variables they would have written, and redacted alike.
  # The call and the response a Request step's error carries are redacted
  # as the exchange's own would be: the query by the tenant's query
  # parameters, the headers as headers, the body by its body patterns, and
  # a body over `recorded_bytes/0` cut like a variable.
  defp redact_error(entry, tenant_id, marks) do
    update_present(entry, :error, fn error ->
      error
      |> update_present(:outputs, &redact_vars_map(&1, tenant_id, marks))
      |> update_present(:request, &redact_error_request(&1, tenant_id))
      |> update_present(:response, &redact_error_response(&1, tenant_id))
    end)
  end

  defp update_present(map, key, fun) do
    key = held_key(map, key)

    case Map.get(map, key) do
      %{} = value -> Map.put(map, key, fun.(value))
      _ -> map
    end
  end

  defp redact_error_request(request, tenant_id) do
    case Map.get(request, "query") do
      %{} = query -> Map.put(request, "query", hide_query_params(query, tenant_id))
      _ -> request
    end
  end

  defp redact_error_response(response, tenant_id) do
    response =
      case Map.get(response, "headers") do
        %{} = headers ->
          Map.put(response, "headers", hide_headers(headers, tenant_id))

        _ ->
          response
      end

    case Map.get(response, "body") do
      nil -> response
      body -> Map.put(response, "body", body |> redact_error_body(tenant_id) |> cut_value())
    end
  end

  # A decoded body is redacted as the text it came as; a redaction that
  # changed it leaves that text.
  defp redact_error_body(body, tenant_id) do
    text = text(body)
    redacted = hide_body(text, tenant_id)
    if redacted == text, do: body, else: redacted
  end

  @doc """
  Variables redacted for `tenant_id` as a record keeps them: each by its
  name as a header, and a marked one (`header_marks/1`) also by the
  header it came from.
  """
  @spec redact_vars_map(map(), Alternera.DataRedactor.scope(), map()) :: map()
  def redact_vars_map(vars, tenant_id, marks \\ %{}) do
    vars
    |> Map.new(fn
      {@outer_key, %{} = outer} ->
        {@outer_key, redact_vars_map(outer, tenant_id, outer_marks(marks))}

      {name, value} ->
        {name, redact_marked(value, Map.get(marks, to_string(name)), tenant_id)}
    end)
    |> hide_headers(tenant_id)
  end

  @doc """
  The marks on the inner parameters of the pipelines around this one
  (`{"in": "outer"}`, `Location.mark_key/1`), keyed by the parameter's
  own name.
  """
  @spec outer_marks(map()) :: map()
  def outer_marks(marks) do
    for {"outer." <> name, mark} <- marks, into: %{}, do: {name, mark}
  end

  @doc """
  The marks on the context names (`{"in": "context"}`,
  `Location.mark_key/1`), keyed by the context name: apart from the
  variables', so a variable and a context name of one name written from two
  headers each keep their own.
  """
  @spec context_marks(map()) :: map()
  def context_marks(marks) do
    for {"context." <> name, mark} <- marks, into: %{}, do: {name, mark}
  end

  defp redact_marked(value, nil, _tenant_id), do: value
  defp redact_marked(_value, @secret_mark, _tenant_id), do: @secret_value

  # All the headers, as a whole variable or at a path inside one: every
  # object in it is redacted key by key, at any depth.
  defp redact_marked(%{} = value, "*", tenant_id) do
    value
    |> Map.new(fn {name, inner} -> {name, redact_marked(inner, "*", tenant_id)} end)
    |> hide_headers(tenant_id)
  end

  defp redact_marked(value, header, tenant_id) when is_binary(header) and header != "*",
    do: Map.fetch!(hide_headers(%{header => value}, tenant_id), header)

  defp redact_marked(value, _mark, _tenant_id), do: value

  # The whole entry is walked: its own summary and those of its later
  # phases and called pipelines (a URL appears under `url` only there).
  defp redact_summary_urls(entry, tenant_id),
    do: hide_url_queries(entry, tenant_id)

  # What the walk above puts in a value's place: the redaction of a record
  # being written, or, under `{:mask, scope}` (`mask_summary/2`), the mask
  # of a record being shown.
  defp hide_headers(headers, {:mask, scope}), do: DataMasker.mask_headers(headers, scope)
  defp hide_headers(headers, tenant_id), do: DataRedactor.redact_headers(headers, tenant_id)

  defp hide_query_params(params, {:mask, scope}), do: DataMasker.mask_query_params(params, scope)

  defp hide_query_params(params, tenant_id),
    do: DataRedactor.redact_query_params(params, tenant_id)

  defp hide_url_query(url, {:mask, scope}), do: DataMasker.mask_url_query(url, scope)
  defp hide_url_query(url, tenant_id), do: DataRedactor.redact_url_query(url, tenant_id)

  defp hide_body(body, {:mask, scope}), do: DataMasker.mask_body(body, scope)
  defp hide_body(body, tenant_id), do: DataRedactor.redact_body(body, tenant_id)

  defp hide_url_queries(term, {:mask, scope}),
    do: DataRedactor.map_urls(term, &DataMasker.mask_url_query(&1, scope))

  defp hide_url_queries(term, tenant_id), do: DataRedactor.redact_url_queries(term, tenant_id)

  @doc """
  One value of a step's Changes record (`Pipelines.Runner`) as a viewer is
  shown it: by its location `at` (as settings), a header under its name, a
  query parameter under its name, a URL with its query masked, a variable,
  context name or Outer parameter as variables are (`shown/4`, with
  `marks`); anything else as it is.
  """
  @spec shown_change(term(), map(), String.t() | nil, term(), map()) :: term()
  def shown_change(nil, _at, _tenant_id, _scope, _marks), do: nil

  def shown_change(value, %{"in" => kind, "name" => name}, tenant_id, scope, _marks)
      when kind in ["request_headers", "response_headers"] and is_binary(name),
      do: Map.fetch!(DataMasker.shown_headers(%{name => value}, tenant_id, scope), name)

  def shown_change(value, %{"in" => "query", "name" => name}, tenant_id, scope, _marks)
      when is_binary(name),
      do: Map.fetch!(DataMasker.shown_query_params(%{name => value}, tenant_id, scope), name)

  def shown_change(value, %{"in" => "url", "name" => "query"}, tenant_id, scope, _marks)
      when is_binary(value) do
    "http://x/?"
    |> Kernel.<>(value)
    |> DataMasker.shown_url(tenant_id, scope)
    |> String.split("?", parts: 2)
    |> List.last()
  end

  def shown_change(value, %{"in" => "url"} = at, tenant_id, scope, _marks)
      when is_binary(value) and not is_map_key(at, "name"),
      do: DataMasker.shown_url(value, tenant_id, scope)

  def shown_change(value, %{"in" => kind, "name" => name}, tenant_id, scope, marks)
      when kind in ["vars", "context", "outer"] and is_binary(name),
      do: Map.fetch!(shown(%{name => value}, tenant_id, scope, marks), name)

  def shown_change(value, _at, _tenant_id, _scope, _marks), do: value

  @doc """
  Variables as a viewer is shown them: each value as text (a string as it
  is, any other value as JSON), redacted by `tenant_id` and masked under
  `scope` (`DataMasker.shown_headers/3`), by its name and, for a marked
  one (`marks`, `header_marks/1`), by the header it came from.
  """
  @spec shown(map() | nil, String.t() | nil, :unmasked | String.t(), map()) :: %{
          String.t() => String.t()
        }
  def shown(vars, tenant_id, scope, marks \\ %{})

  def shown(nil, _tenant_id, _scope, _marks), do: %{}

  def shown(vars, tenant_id, scope, marks) when is_map(vars) do
    vars
    |> Map.new(fn {name, value} ->
      name = to_string(name)
      {name, shown_marked(value, Map.get(marks, name), tenant_id, scope)}
    end)
    |> DataMasker.shown_headers(tenant_id, scope)
  end

  @doc """
  What a template read (`text`) from a value marked `mark`, at `segments`
  inside it, shown as that part of the value is when the whole is shown
  (`shown/4`): a secret one as the placeholder; under `"*"` (all the
  headers) an object key by key and a single value as the header its last
  segment names; under a header's name, as that header. `name`, the
  variable, context name or input it was read from, masks it by that name
  too; a step's output passes `nil`, since its name is no header.
  """
  @spec shown_read(
          String.t(),
          String.t() | nil,
          [String.t()],
          String.t() | nil,
          String.t() | nil,
          :unmasked | String.t()
        ) :: String.t()
  def shown_read("", _mark, _segments, _name, _tenant_id, _scope), do: ""

  def shown_read(text, mark, segments, name, tenant_id, scope) do
    text
    |> shown_read_marked(mark, segments, tenant_id, scope)
    |> shown_as_header(name, tenant_id, scope)
  end

  defp shown_read_marked(_text, @secret_mark, _segments, _tenant_id, _scope), do: @secret_value

  defp shown_read_marked(text, "*", segments, tenant_id, scope) do
    case Jason.decode(text) do
      {:ok, %{} = value} ->
        value |> shown_all(tenant_id, scope) |> text()

      # All the headers read whole, yet not an object: nothing names the
      # header, so nothing tells whether it is safe to show.
      _single when segments == [] ->
        @secret_value

      _single ->
        shown_as_header(text, List.last(segments), tenant_id, scope)
    end
  end

  defp shown_read_marked(text, header, _segments, tenant_id, scope),
    do: shown_as_header(text, header, tenant_id, scope)

  defp shown_as_header(text, nil, _tenant_id, _scope), do: text

  defp shown_as_header(text, header, tenant_id, scope),
    do: Map.fetch!(DataMasker.shown_headers(%{header => text}, tenant_id, scope), header)

  @doc """
  What a template read (`text`) from a failed step's call or answer
  (`${error.request…}`, `${error.response…}`, `${error.answer…}`, at
  `segments` inside it) as a viewer is shown it: its headers as headers,
  its URL and query parameters as the exchange's are. A body is left to
  the body masking of the whole text.
  """
  @spec shown_error_read(String.t(), [String.t()], String.t() | nil, :unmasked | String.t()) ::
          String.t()
  def shown_error_read(text, segments, tenant_id, scope),
    do: shown_error_part(text, segments, tenant_id, scope)

  defp shown_error_part("", _segments, _tenant_id, _scope), do: ""

  defp shown_error_part(text, ["headers" | rest], tenant_id, scope),
    do: shown_read(text, "*", ["headers" | rest], nil, tenant_id, scope)

  defp shown_error_part(text, ["url"], tenant_id, scope),
    do: DataMasker.shown_url(text, tenant_id, scope)

  defp shown_error_part(text, ["query" | rest], tenant_id, scope) do
    case {Jason.decode(text), rest} do
      {{:ok, %{} = query}, []} ->
        query |> DataMasker.shown_query_params(tenant_id, scope) |> Jason.encode!()

      {_value, [name | _]} ->
        Map.fetch!(DataMasker.shown_query_params(%{name => text}, tenant_id, scope), name)

      {_not_an_object, []} ->
        text
    end
  end

  defp shown_error_part(text, [], tenant_id, scope) do
    case Jason.decode(text) do
      {:ok, %{} = message} ->
        message
        |> Map.new(fn
          {"headers", %{} = headers} ->
            shown =
              headers
              |> Jason.encode!()
              |> shown_read("*", ["headers"], nil, tenant_id, scope)
              |> Jason.decode!()

            {"headers", shown}

          {"url", url} when is_binary(url) ->
            {"url", DataMasker.shown_url(url, tenant_id, scope)}

          {"query", %{} = query} ->
            {"query", DataMasker.shown_query_params(query, tenant_id, scope)}

          other ->
            other
        end)
        |> Jason.encode!()

      _not_an_object ->
        text
    end
  end

  defp shown_error_part(text, _segments, _tenant_id, _scope), do: text

  @doc """
  The marks on the outputs of every step in `term` (outcomes, summaries,
  lists of them; a step's entry is a map with a `summary` and its id under
  `id` or `step_id`), keyed `steps.<id>.<output>`: a step's `headers`
  output is all the headers (`"*"`), its `header_outputs` mark theirs
  (`output_marks/1`), and a `secret_outputs` step's `value` is a secret.
  A step of the same id in another pipeline marks the same keys; a later
  one's mark takes the place of an earlier one's.
  """
  @spec step_output_marks(term()) :: %{String.t() => String.t()}
  def step_output_marks(term), do: collect_output_marks(term, %{})

  defp collect_output_marks(%_{} = _struct, acc), do: acc

  defp collect_output_marks(%{} = map, acc) do
    acc =
      case entry_id(map) do
        id when is_binary(id) and id != "" ->
          Map.merge(acc, own_output_marks(id, map), fn _key, kept, new -> stricter(kept, new) end)

        _none ->
          acc
      end

    Enum.reduce(map, acc, fn {_key, value}, acc -> collect_output_marks(value, acc) end)
  end

  defp collect_output_marks(list, acc) when is_list(list),
    do: Enum.reduce(list, acc, &collect_output_marks/2)

  defp collect_output_marks(_other, acc), do: acc

  # Two steps with the same id (in two pipelines) mark the same read: the
  # secret mark wins, so a later step never unmasks an earlier secret.
  defp stricter(@secret_mark, _new), do: @secret_mark
  defp stricter(_kept, new), do: new

  defp entry_id(map) do
    if Map.has_key?(map, :summary) or Map.has_key?(map, "summary"),
      do:
        Map.get(map, :id) || Map.get(map, "id") || Map.get(map, :step_id) ||
          Map.get(map, "step_id")
  end

  defp own_output_marks(id, entry) do
    summary =
      case Map.get(entry, :summary) || Map.get(entry, "summary") do
        %{} = summary -> summary
        _none -> %{}
      end

    secret =
      if Map.get(summary, :secret_outputs) == true or Map.get(summary, "secret_outputs") == true,
        do: %{"value" => @secret_mark},
        else: %{}

    %{"headers" => "*"}
    |> Map.merge(output_marks(entry))
    |> Map.merge(secret)
    |> Map.new(fn {output, mark} -> {"steps.#{id}.#{output}", mark} end)
  end

  defp shown_marked(value, nil, _tenant_id, _scope), do: text(value)
  defp shown_marked(_value, @secret_mark, _tenant_id, _scope), do: @secret_value

  defp shown_marked(%{} = value, "*", tenant_id, scope),
    do: value |> shown_all(tenant_id, scope) |> text()

  defp shown_marked(value, header, tenant_id, scope) when is_binary(header) and header != "*",
    do: Map.fetch!(DataMasker.shown_headers(%{header => text(value)}, tenant_id, scope), header)

  defp shown_marked(value, _mark, _tenant_id, _scope), do: text(value)

  # All the headers, masked key by key in every object at any depth; a
  # header's value as text, an object inside as an object.
  defp shown_all(value, tenant_id, scope) do
    {objects, values} = Enum.split_with(value, fn {_name, inner} -> plain_map?(inner) end)

    values
    |> Map.new(fn {name, header} -> {to_string(name), text(header)} end)
    |> DataMasker.shown_headers(tenant_id, scope)
    |> Map.merge(
      Map.new(objects, fn {name, inner} ->
        {to_string(name), shown_all(inner, tenant_id, scope)}
      end)
    )
  end

  defp plain_map?(%{} = value), do: not cut?(value)
  defp plain_map?(_value), do: false

  # The variable floor (`Location.max_var_bytes/0`): a value any tenant may
  # hold is recorded whole; only a body-sized one is cut. Decided 2026-10-09.
  @recorded_bytes 65_536

  @doc "The most bytes of a variable's text an execution record keeps."
  @spec recorded_bytes() :: pos_integer()
  def recorded_bytes, do: @recorded_bytes

  @doc """
  The variables as an execution record keeps them: a value whose text (a
  string as it is, any other value as JSON) is over `recorded_bytes/0` is
  replaced by `%{"$cut" => true, "bytes" => size, "head" => first bytes}`,
  the head cut on a character boundary. A variable may hold a body
  (as large as the tenant's `body_inspect_max_bytes`), and the summary
  copies the variables after every step that wrote, so the record would
  otherwise hold the body once per step. String keys, so the stored and
  the in-memory copy read alike.
  """
  @spec cut(map()) :: map()
  def cut(vars) when is_map(vars),
    do: Map.new(vars, fn {name, value} -> {name, cut_value(value)} end)

  # A value cut by an earlier step's record passes as it is. Only the exact
  # shape counts: a script or a body can hold a map that says `"$cut"`, and
  # anything else is measured like any value.
  defp cut_value(value) do
    cond do
      cut?(value) -> value
      is_binary(value) -> cut_text(value, value)
      is_map(value) or is_list(value) -> cut_text(text(value), value)
      # A number, a boolean or nil is never near the limit.
      true -> value
    end
  end

  defp cut_text(text, value) do
    if byte_size(text) > @recorded_bytes,
      do: %{"$cut" => true, "bytes" => byte_size(text), "head" => head(text, @recorded_bytes)},
      else: value
  end

  defp cut?(%{"$cut" => true, "bytes" => bytes, "head" => head} = marker)
       when map_size(marker) == 3 and is_integer(bytes) and is_binary(head),
       do: byte_size(head) <= @recorded_bytes

  defp cut?(_value), do: false

  # The longest prefix of at most `bytes` bytes that is valid UTF-8.
  defp head(text, bytes) do
    prefix = binary_part(text, 0, bytes)

    if String.valid?(prefix) or bytes == 0,
      do: prefix,
      else: head(text, bytes - 1)
  end

  defp text(value) when is_binary(value), do: value

  defp text(%{"bytes" => bytes, "head" => head} = value) do
    if cut?(value), do: head <> "… (cut, #{bytes} bytes)", else: json(value)
  end

  defp text(value), do: json(value)

  defp json(value) do
    case Jason.encode(value) do
      {:ok, json} -> json
      {:error, _reason} -> inspect(value)
    end
  end
end
