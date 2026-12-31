defmodule AlterneraWeb.SimulationLive.Form do
  @moduledoc """
  A simulation (`Alternera.Testing.Simulation`) as its page edits it.

  What is typed is kept as it was typed, so a half-typed number is not lost
  and `errors/1` can say what is wrong with it; `attrs/2` gives what is
  stored. A sent request and a rule go by a `key` of the page (`"s1"`,
  `"r2"`), which names their inputs and events; their stored `id`, which
  names them in a run's result, is kept beside it.

  The send rows are kept as two lists: `sends`, the saved requests at a
  steady rate, and `recorded`, the rows that name requests of the recorded
  window (`"w3"`), whose order decides. They are stored as one, the saved
  ones first.
  """

  alias Alternera.HostPattern
  alias Alternera.Matching
  alias Alternera.Testing.Simulation
  alias Alternera.Testing.Simulation.Rows
  alias Alternera.Testing.Simulator.Hosts
  alias Alternera.Testing.Simulator.Rules
  alias AlterneraWeb.Components.ConditionEditor
  alias AlterneraWeb.Components.HostPatternField

  @units ~w(second minute hour)
  @max_rate 100_000
  @max_volume 10_000
  @max_name 200
  @max_typed 40
  @max_speed 1000
  @min_speed 0.01
  @max_repeat 1000
  @max_factor 100
  @max_header 100
  @header ~r/\A[A-Za-z0-9!#$%&'*+.^_`|~-]+\z/

  @type t :: map()

  # -- from and to what is stored --------------------------------------------

  @doc "A simulation not saved yet."
  @spec new() :: t()
  def new do
    %{
      name: "",
      environment_id: "",
      minutes: "10",
      stop: "50",
      sends: [],
      rules: [],
      recorded: [],
      rest: "none",
      rest_mock_ids: [],
      rest_factor: "1",
      rest_volume: "1",
      rest_pipeline_id: "",
      speed: "1",
      repeat: "1",
      sequence_header: "",
      correlation_headers: "",
      steps: [],
      seq: 0
    }
  end

  @doc "A saved simulation. `saved_id` is the built-in Saved environment's, the same as none."
  @spec of(struct(), String.t() | nil) :: t()
  def of(%Simulation{} = simulation, saved_id \\ nil) do
    {recorded, saved} = Enum.split_with(simulation.send_rows, &Rows.recorded?/1)
    sends = numbered(saved, "s", &send_of/2)
    recorded = numbered(recorded, "w", &recorded_of/2)
    rules = numbered(simulation.answer_rules, "r", &rule_of/2)

    %{
      name: simulation.name,
      environment_id:
        if(simulation.environment_id == saved_id, do: "", else: simulation.environment_id || ""),
      minutes: text(Float.round(simulation.duration_seconds / 60, 4)),
      stop: to_string(simulation.stop_at_failed_percent),
      sends: sends,
      rules: rules,
      recorded: recorded,
      rest: rest_of(simulation),
      rest_mock_ids: simulation.rest_mock_ids,
      rest_factor: text(simulation.rest_time_factor),
      rest_volume: text(simulation.rest_volume),
      rest_pipeline_id: simulation.rest_pipeline_id || "",
      speed: text(simulation.playback_speed),
      repeat: text(simulation.repeat),
      sequence_header: simulation.sequence_header || "",
      correlation_headers: Enum.join(simulation.correlation_headers, ", "),
      steps: simulation.allowed_steps,
      seq: Enum.max([length(sends), length(recorded), length(rules)])
    }
  end

  defp rest_of(%{rest_answer: "recorded"}), do: "recorded"
  defp rest_of(%{rest_mock_ids: []}), do: "none"
  defp rest_of(_mocks), do: "mock"

  defp numbered(rows, letter, fun) do
    rows |> Enum.with_index(1) |> Enum.map(fn {row, n} -> fun.(row, "#{letter}#{n}") end)
  end

  defp send_of(row, key) do
    %{
      key: key,
      id: row["id"],
      saved_request_id: row["saved_request_id"],
      rate: text(row["rate"]),
      per: row["per"],
      volume: text(row["volume"]),
      pipeline_id: row["pipeline_id"] || ""
    }
  end

  defp recorded_of(row, key) do
    row
    |> matched_of(key)
    |> Map.merge(%{volume: text(row["volume"]), pipeline_id: row["pipeline_id"] || ""})
  end

  # The host and conditions of a row that matches requests.
  defp matched_of(row, key) do
    any? = row["host_pattern"] == nil or HostPatternField.any_host_pattern?(row["host_pattern"])

    %{
      key: key,
      id: row["id"],
      any_host: any?,
      host: if(any?, do: "", else: row["host_pattern"]),
      conditions: conditions_of(row["conditions"])
    }
  end

  defp rule_of(row, key) do
    row
    |> matched_of(key)
    |> Map.merge(%{
      answer: row["answer"],
      factor: text(row["time_factor"] || 1),
      mock_ids: row["mock_ids"] || [],
      pipeline_id: row["pipeline_id"] || "",
      allow_writes: row["allow_writes"] == true
    })
  end

  # The condition editor's map. Those switched off elsewhere decide nothing.
  defp conditions_of(conditions) do
    conditions
    |> Matching.conditions()
    |> Enum.with_index()
    |> Map.new(fn {condition, index} -> {to_string(index), condition} end)
  end

  @doc """
  What is stored. `steps` are the keys of the steps that can be ticked now,
  so a ticked one that is gone is left out; `:unread` keeps them all.
  """
  @spec attrs(t(), [String.t()] | :unread) :: {:ok, map()} | {:error, map()}
  def attrs(form, steps) do
    errors = errors(form)

    if errors == %{} do
      {:ok, stop} = whole(form.stop)

      {:ok,
       %{
         name: String.trim(form.name),
         environment_id: blank_to_nil(form.environment_id),
         duration_seconds: seconds(form),
         stop_at_failed_percent: stop,
         send_rows:
           Enum.map(form.sends, &send_attrs/1) ++ Enum.map(form.recorded, &recorded_attrs/1),
         answer_rules: Enum.map(form.rules, &rule_attrs/1),
         rest_mock_ids: if(form.rest == "mock", do: form.rest_mock_ids, else: []),
         rest_answer: if(form.rest == "recorded", do: "recorded", else: "mock"),
         rest_time_factor: factor(form.rest, form.rest_factor) * 1.0,
         rest_volume: volume(%{volume: form.rest_volume}) * 1.0,
         rest_pipeline_id: blank_to_nil(form.rest_pipeline_id),
         playback_speed: speed(form) * 1.0,
         repeat: repeat(form),
         sequence_header: blank_to_nil(String.trim(form.sequence_header)),
         correlation_headers: header_names(form.correlation_headers),
         allowed_steps:
           if(steps == :unread, do: form.steps, else: Enum.filter(form.steps, &(&1 in steps)))
       }}
    else
      {:error, errors}
    end
  end

  defp send_attrs(row) do
    {:ok, rate} = number(row.rate)
    {:ok, volume} = number(row.volume)

    %{
      "id" => row.id,
      "saved_request_id" => row.saved_request_id,
      "rate" => rate,
      "per" => row.per,
      "volume" => volume,
      "pipeline_id" => blank_to_nil(row.pipeline_id)
    }
  end

  defp recorded_attrs(row) do
    {:ok, volume} = number(row.volume)

    row
    |> matched_attrs()
    |> Map.merge(%{
      "kind" => "recorded",
      "volume" => volume,
      "pipeline_id" => blank_to_nil(row.pipeline_id)
    })
  end

  defp matched_attrs(row) do
    {:ok, host} = if row.any_host, do: {:ok, :any}, else: HostPattern.parse(row.host)

    %{
      "id" => row.id,
      "host_pattern" => HostPattern.to_string(host),
      "conditions" => conditions(row)
    }
  end

  defp rule_attrs(rule) do
    common = rule |> matched_attrs() |> Map.put("answer", rule.answer)

    Map.merge(
      common,
      case rule.answer do
        "mock" ->
          %{"mock_ids" => rule.mock_ids}

        "real" ->
          %{
            "pipeline_id" => blank_to_nil(rule.pipeline_id),
            "allow_writes" => rule.allow_writes
          }

        "recorded" ->
          %{"time_factor" => factor("recorded", rule.factor)}
      end
    )
  end

  @doc """
  The rows, rules and what is said of everything else as they would be
  stored, for `Simulator.Outline`; `:error` while one of them cannot be.
  """
  @spec working(t()) :: {:ok, map()} | :error
  def working(form) do
    wrong? =
      form
      |> errors()
      |> Enum.any?(fn
        {{_key, field}, _error} -> field in [:host, :conditions, :volume, :factor]
        {field, _error} -> field == :rest_volume
      end)

    if wrong? do
      :error
    else
      {:ok,
       %{
         send_rows: Enum.map(form.recorded, &recorded_attrs/1),
         answer_rules: Enum.map(form.rules, &rule_attrs/1),
         rest_volume: volume(%{volume: form.rest_volume}) * 1.0,
         rest_pipeline_id: blank_to_nil(form.rest_pipeline_id),
         rest_answer: if(form.rest == "recorded", do: "recorded", else: "mock"),
         rest_mock_ids: if(form.rest == "mock", do: form.rest_mock_ids, else: [])
       }}
    end
  end

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(text), do: text

  @doc "Whether the two would be stored as the same."
  @spec same?(t(), t()) :: boolean()
  def same?(a, b), do: comparable(a) == comparable(b)

  defp comparable(form) do
    %{
      form
      | seq: 0,
        steps: Enum.sort(form.steps),
        rest_mock_ids: if(form.rest == "mock", do: form.rest_mock_ids, else: []),
        # Neither row's key is stored: a form saved and read again has others.
        rest_factor: if(form.rest == "recorded", do: form.rest_factor, else: "1"),
        sequence_header: String.trim(form.sequence_header),
        correlation_headers: header_names(form.correlation_headers),
        sends: Enum.map(form.sends, &%{&1 | key: nil}),
        recorded: Enum.map(form.recorded, &comparable_match/1),
        rules: Enum.map(form.rules, &comparable_rule/1)
    }
  end

  defp comparable_match(row) do
    row = %{row | key: nil, conditions: conditions(row)}
    if row.any_host, do: %{row | host: ""}, else: row
  end

  defp comparable_rule(rule) do
    rule = comparable_match(rule)

    case rule.answer do
      "mock" -> %{rule | pipeline_id: "", allow_writes: false, factor: "1"}
      "real" -> %{rule | mock_ids: [], factor: "1"}
      "recorded" -> %{rule | mock_ids: [], pipeline_id: "", allow_writes: false}
    end
  end

  # -- what is typed ---------------------------------------------------------

  @doc """
  The page's posted fields over the form. Only what the page offers is
  taken: `known` holds the ids of the environments and the pipelines, and
  the keys of the steps.
  """
  @spec put(t(), map(), %{
          environments: [String.t()],
          pipelines: [String.t()],
          steps: [String.t()]
        }) :: t()
  def put(form, params, known) do
    fields = group(params, "simulation")
    sends = group(params, "send")
    recorded = group(params, "recorded")
    rules = group(params, "rule")
    rest = group(params, "rest")

    %{
      form
      | name: typed(fields["name"], form.name),
        minutes: typed(fields["minutes"], form.minutes),
        stop: typed(fields["stop"], form.stop),
        environment_id:
          one_of(fields["environment_id"], ["" | known.environments], form.environment_id),
        speed: typed(fields["speed"], form.speed),
        repeat: typed(fields["repeat"], form.repeat),
        sequence_header: typed(fields["sequence_header"], form.sequence_header),
        correlation_headers: typed(fields["correlation_headers"], form.correlation_headers),
        sends: Enum.map(form.sends, &put_send(&1, group(sends, &1.key), known)),
        recorded: Enum.map(form.recorded, &put_recorded(&1, group(recorded, &1.key), known)),
        rules: Enum.map(form.rules, &put_rule_fields(&1, group(rules, &1.key), known)),
        rest: one_of(rest["answer"], ~w(recorded mock none), form.rest),
        rest_factor: typed(rest["factor"], form.rest_factor),
        rest_volume: typed(rest["volume"], form.rest_volume),
        rest_pipeline_id:
          one_of(rest["pipeline_id"], ["" | known.pipelines], form.rest_pipeline_id),
        steps: put_steps(params["steps"], form.steps, known.steps)
    }
  end

  defp put_send(row, fields, known) do
    %{
      row
      | rate: typed(fields["rate"], row.rate),
        per: one_of(fields["per"], @units, row.per),
        volume: typed(fields["volume"], row.volume),
        pipeline_id: one_of(fields["pipeline_id"], ["" | known.pipelines], row.pipeline_id)
    }
  end

  defp put_recorded(row, fields, known) do
    %{
      row
      | host: if(row.any_host, do: row.host, else: typed(fields["host"], row.host)),
        volume: typed(fields["volume"], row.volume),
        pipeline_id: one_of(fields["pipeline_id"], ["" | known.pipelines], row.pipeline_id)
    }
  end

  defp put_rule_fields(rule, fields, known) do
    %{
      rule
      | answer: one_of(fields["answer"], ~w(mock real recorded), rule.answer),
        factor: typed(fields["factor"], rule.factor),
        host: if(rule.any_host, do: rule.host, else: typed(fields["host"], rule.host)),
        pipeline_id: one_of(fields["pipeline_id"], ["" | known.pipelines], rule.pipeline_id),
        allow_writes:
          one_of(fields["allow_writes"], ~w(true false), to_string(rule.allow_writes)) == "true"
    }
  end

  defp put_steps(ticked, steps, known) when is_list(ticked),
    do: Enum.reject(steps, &(&1 in known)) ++ Enum.filter(known, &(&1 in ticked))

  defp put_steps(_not_posted, steps, _known), do: steps

  defp group(params, name) do
    case params[name] do
      %{} = fields -> fields
      _none -> %{}
    end
  end

  defp typed(text, _before) when is_binary(text), do: text
  defp typed(_not_posted, before), do: before

  defp one_of(value, offered, before), do: if(value in offered, do: value, else: before)

  # -- the rows --------------------------------------------------------------

  @doc "The form with a saved request added, sent 10 times a minute."
  @spec add_request(t(), String.t(), String.t()) :: t()
  def add_request(form, saved_request_id, pipeline_id \\ "") do
    seq = form.seq + 1

    row = %{
      key: "s#{seq}",
      id: Uniq.UUID.uuid7(),
      saved_request_id: saved_request_id,
      rate: "10",
      per: "minute",
      volume: "1",
      pipeline_id: pipeline_id
    }

    %{form | sends: form.sends ++ [row], seq: seq}
  end

  @spec remove_request(t(), String.t()) :: t()
  def remove_request(form, key), do: %{form | sends: Enum.reject(form.sends, &(&1.key == key))}

  @doc "The form with a rule added last, and the rule's key."
  @spec add_rule(t()) :: {t(), String.t()}
  def add_rule(form) do
    seq = form.seq + 1

    rule = %{
      key: "r#{seq}",
      id: Uniq.UUID.uuid7(),
      any_host: false,
      host: "",
      conditions: %{},
      answer: "mock",
      factor: "1",
      mock_ids: [],
      pipeline_id: "",
      allow_writes: false
    }

    {%{form | rules: form.rules ++ [rule], seq: seq}, rule.key}
  end

  @doc "The form with a row of recorded requests added last, and the row's key."
  @spec add_recorded(t()) :: {t(), String.t()}
  def add_recorded(form) do
    seq = form.seq + 1

    row = %{
      key: "w#{seq}",
      id: Uniq.UUID.uuid7(),
      any_host: false,
      host: "",
      conditions: %{},
      volume: "1",
      pipeline_id: ""
    }

    {%{form | recorded: form.recorded ++ [row], seq: seq}, row.key}
  end

  @doc "The form without the answer rule, or the row of recorded requests, `key`."
  @spec remove_rule(t(), String.t()) :: t()
  def remove_rule(form, key) do
    %{
      form
      | rules: Enum.reject(form.rules, &(&1.key == key)),
        recorded: Enum.reject(form.recorded, &(&1.key == key))
    }
  end

  @doc """
  The form with a rule, or a row of recorded requests, one place up or down
  in its own list. At the end of the list it stays.
  """
  @spec move_rule(t(), String.t(), :up | :down) :: t()
  def move_rule(form, key, way) do
    %{form | rules: moved(form.rules, key, way), recorded: moved(form.recorded, key, way)}
  end

  defp moved(rows, key, way) do
    from = Enum.find_index(rows, &(&1.key == key))
    to = from && if(way == :up, do: from - 1, else: from + 1)
    if to && to in 0..(length(rows) - 1)//1, do: Enum.slide(rows, from, to), else: rows
  end

  @spec rule(t(), String.t() | nil) :: map() | nil
  def rule(form, key), do: Enum.find(form.rules, &(&1.key == key))

  @doc """
  The form with `fun` applied to the rule, or the row of recorded requests,
  `key`, if it is there.
  """
  @spec update_rule(t(), String.t() | nil, (map() -> map())) :: t()
  def update_rule(form, key, fun) do
    update = fn
      %{key: ^key} = row -> fun.(row)
      row -> row
    end

    %{form | rules: Enum.map(form.rules, update), recorded: Enum.map(form.recorded, update)}
  end

  @doc "The mocks of a rule, or of `\"rest\"`, Everything else."
  @spec mock_ids(t(), String.t()) :: [String.t()]
  def mock_ids(form, "rest"), do: form.rest_mock_ids
  def mock_ids(form, key), do: (rule(form, key) || %{mock_ids: []}).mock_ids

  @spec put_mock_ids(t(), String.t(), [String.t()]) :: t()
  def put_mock_ids(form, "rest", ids), do: %{form | rest_mock_ids: ids}
  def put_mock_ids(form, key, ids), do: update_rule(form, key, &%{&1 | mock_ids: ids})

  # -- a rule's conditions ---------------------------------------------------

  @doc "The condition types a rule may use, `{label, type}`: none that reads the body."
  @spec condition_types() :: [{String.t(), String.t()}]
  def condition_types,
    do:
      Enum.reject(ConditionEditor.match_types(), fn {_label, type} ->
        type in Matching.body_types()
      end)

  @doc "A rule's conditions in the order the editor shows them."
  @spec conditions(map()) :: [map()]
  def conditions(rule) do
    rule.conditions
    |> Enum.sort_by(fn {key, _condition} -> ConditionEditor.key_number(key) end)
    |> Enum.map(&elem(&1, 1))
  end

  @spec add_condition(map(), String.t()) :: map()
  def add_condition(rule, type) do
    last = rule.conditions |> Map.keys() |> Enum.map(&ConditionEditor.key_number/1)
    key = to_string(Enum.max(last, fn -> -1 end) + 1)
    put_in(rule.conditions[key], ConditionEditor.default_condition(type))
  end

  @spec put_condition(map(), String.t(), String.t(), term()) :: map()
  def put_condition(rule, key, field, value) do
    if is_map_key(rule.conditions, key),
      do: put_in(rule.conditions[key][field], value),
      else: rule
  end

  # -- what is wrong ---------------------------------------------------------

  @doc """
  What keeps the form from being saved, by field: `:name`, `:minutes`,
  `:stop`, or `{key, field}` for a row's.
  """
  @spec errors(t()) :: %{optional(atom() | {String.t(), atom()}) => String.t()}
  def errors(form) do
    [
      {:name, name_error(form.name)},
      {:minutes, unless(seconds(form), do: "Type a number of minutes, 24 hours at most.")},
      {:stop, stop_error(form.stop)},
      {{"rest", :mocks},
       if(form.rest == "mock" and form.rest_mock_ids == [],
         do: "Choose at least one mock, or Nothing."
       )},
      {{"rest", :factor}, factor_error(form.rest, form.rest_factor)},
      {:rest_volume,
       unless(volume(%{volume: form.rest_volume}), do: "Type a number from 0 to 10,000.")},
      {:speed, unless(speed(form), do: "Type a number from 0.01 to 1,000.")},
      {:repeat, unless(repeat(form), do: "Type a whole number from 1 to 1,000.")},
      {:sequence_header, sequence_header_error(form.sequence_header)},
      {:correlation_headers, correlation_headers_error(form.correlation_headers)}
      | Enum.flat_map(form.sends, &send_errors/1) ++
          Enum.flat_map(form.recorded, &recorded_errors/1) ++
          Enum.flat_map(form.rules, &rule_errors/1)
    ]
    |> Enum.reject(fn {_field, error} -> is_nil(error) end)
    |> Map.new()
  end

  @doc "The errors of `errors/1` in a number typed, said at once; the others wait for Save."
  @spec typing_errors(map()) :: map()
  def typing_errors(errors) do
    Map.filter(errors, fn
      {{_key, field}, _error} -> field in [:rate, :volume, :factor]
      {field, _error} -> field in [:minutes, :stop, :speed, :repeat, :rest_volume]
    end)
  end

  @doc "What keeps `form` from being saved, each with the field or the row it is about, in the page's order."
  @spec problems(t()) :: [String.t()]
  def problems(form) do
    places =
      numbered(form.sends, "Saved request") ++
        numbered(form.recorded, "Recorded requests, row") ++ numbered(form.rules, "Rule")

    order = places |> Enum.with_index() |> Map.new(fn {{key, _name}, at} -> {key, at} end)
    names = Map.new(places)

    form
    |> errors()
    |> Enum.sort_by(fn
      {{key, _field}, _error} -> order[key] || length(places)
      {_field, _error} -> -1
    end)
    |> Enum.map(fn
      {{key, _field}, error} -> "#{names[key] || "Everything else"}: #{error}"
      {field, error} -> "#{field_name(field)}: #{error}"
    end)
  end

  defp numbered(rows, name),
    do: for({row, n} <- Enum.with_index(rows, 1), do: {row.key, "#{name} #{n}"})

  defp field_name(:name), do: "Name"
  defp field_name(:minutes), do: "Runs for"
  defp field_name(:stop), do: "Stops by itself when"
  defp field_name(:rest_volume), do: "Volume of everything else"
  defp field_name(:speed), do: "Playback speed"
  defp field_name(:repeat), do: "Repeat"
  defp field_name(:sequence_header), do: "Sequence header"
  defp field_name(:correlation_headers), do: "Correlation headers"

  defp name_error(name) do
    case String.length(String.trim(name)) do
      0 -> "Give the simulation a name."
      length when length > @max_name -> "At most #{@max_name} characters."
      _ok -> nil
    end
  end

  defp stop_error(text) do
    case whole(text) do
      {:ok, percent} when percent in 1..100 -> nil
      _other -> "Type a whole number from 1 to 100."
    end
  end

  defp send_errors(row) do
    [
      {{row.key, :rate},
       unless(rate(row),
         do: "Type a number above 0, at most 100,000. To leave it out, set its Volume to 0."
       )},
      {{row.key, :volume}, unless(volume(row), do: "Type a number from 0 to 10,000.")}
    ]
  end

  defp recorded_errors(row) do
    [
      {{row.key, :volume}, unless(volume(row), do: "Type a number from 0 to 10,000.")}
      | match_errors(row)
    ]
  end

  defp match_errors(row) do
    [
      {{row.key, :host}, unless(row.any_host, do: host_error(row.host))},
      {{row.key, :conditions}, conditions_error(row)}
    ]
  end

  defp rule_errors(rule) do
    [
      {{rule.key, :mocks},
       if(rule.answer == "mock" and rule.mock_ids == [], do: "Choose at least one mock.")},
      {{rule.key, :factor}, factor_error(rule.answer, rule.factor)}
      | match_errors(rule)
    ]
  end

  defp factor_error("recorded", text) do
    case number(text) do
      {:ok, factor} when factor <= @max_factor -> nil
      _other -> "Type a number from 0 to 100."
    end
  end

  defp factor_error(_answer, _text), do: nil

  # What the recorded time is multiplied by; 1 where it is not used.
  defp factor("recorded", text) do
    {:ok, factor} = number(text)
    factor
  end

  defp factor(_answer, _text), do: 1

  defp sequence_header_error(text) do
    case String.trim(text) do
      "" -> nil
      name -> header_error(name)
    end
  end

  defp correlation_headers_error(text),
    do: text |> header_names() |> Enum.find_value(&header_error/1)

  defp header_error(name) do
    cond do
      String.length(name) > @max_header -> "A header name has at most #{@max_header} characters."
      name =~ @header -> nil
      true -> "#{String.slice(name, 0, 40)} is not a header name."
    end
  end

  @doc "The header names of a list typed with commas between them."
  @spec header_names(String.t()) :: [String.t()]
  def header_names(text),
    do: text |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

  # The first of its conditions that no request could meet.
  defp conditions_error(rule) do
    Enum.find_value(conditions(rule), fn condition ->
      if error = Rows.condition_error(condition),
        do: "#{ConditionEditor.type_label(condition["type"])} #{error}."
    end)
  end

  defp host_error(host) do
    case HostPatternField.kind(host) do
      :empty -> "Give a host, or choose Any host."
      {:invalid, message} -> message
      _host -> nil
    end
  end

  # -- numbers ---------------------------------------------------------------

  @doc """
  A number as typed: `0.5`, `0,5` and `1,000`, which is a thousand, as the
  page writes one.
  """
  @spec number(String.t()) :: {:ok, number()} | :error
  def number(text) do
    text = String.trim(text)

    cond do
      byte_size(text) > @max_typed ->
        :error

      text =~ ~r/\A[1-9]\d{0,2}(,\d{3})+\z/ ->
        {:ok, text |> String.replace(",", "") |> String.to_integer()}

      text =~ ~r/\A\d+\z/ ->
        {:ok, String.to_integer(text)}

      text =~ ~r/\A\d*[.,]\d+\z/ ->
        {:ok, String.to_float("0" <> String.replace(text, ",", "."))}

      true ->
        :error
    end
  end

  defp whole(text) do
    case number(text) do
      {:ok, n} when is_integer(n) -> {:ok, n}
      _other -> :error
    end
  end

  defp text(n) when is_integer(n), do: Integer.to_string(n)

  defp text(n) when is_float(n) do
    if n == trunc(n),
      do: Integer.to_string(trunc(n)),
      else: :erlang.float_to_binary(n, [:compact, decimals: 15])
  end

  defp rate(row) do
    case number(row.rate) do
      {:ok, rate} when rate > 0 and rate <= @max_rate -> rate
      _other -> nil
    end
  end

  defp volume(row) do
    case number(row.volume) do
      {:ok, volume} when volume <= @max_volume -> volume
      _other -> nil
    end
  end

  defp speed(form) do
    case number(form.speed) do
      {:ok, speed} when speed >= @min_speed and speed <= @max_speed -> speed
      _other -> nil
    end
  end

  defp repeat(form) do
    case whole(form.repeat) do
      {:ok, repeat} when repeat in 1..@max_repeat -> repeat
      _other -> nil
    end
  end

  @doc """
  Whether a run would play the recorded window: something of it has a Volume
  above 0 (`Simulator.Plan`).
  """
  @spec plays?(t()) :: boolean()
  def plays?(form) do
    Enum.any?([%{volume: form.rest_volume} | form.recorded], &((volume(&1) || 0) > 0))
  end

  @doc """
  How long one pass of a window of `window_s` seconds takes at the playback
  speed, and all the passes as a run plays them, a day at most: `{pass_s,
  run_s}`, or nil while the speed or Repeat is not a number.
  """
  @spec played(t(), number()) :: {pos_integer(), pos_integer()} | nil
  def played(form, window_s) do
    with speed when speed != nil <- speed(form),
         repeat when repeat != nil <- repeat(form) do
      {max(ceil(window_s / speed), 1),
       ceil(window_s / speed * repeat) |> max(1) |> min(Simulation.max_duration_s())}
    end
  end

  @doc "How many times the window is played; nil while it is not a number."
  @spec passes(t()) :: pos_integer() | nil
  def passes(form), do: repeat(form)

  @doc "How long a run sends, in seconds, or nil while it is not a length."
  @spec seconds(t()) :: pos_integer() | nil
  def seconds(form) do
    with {:ok, minutes} <- number(form.minutes),
         seconds = round(minutes * 60),
         true <- seconds in 1..Simulation.max_duration_s() do
      seconds
    else
      _other -> nil
    end
  end

  @doc "A sent request's rate times its Volume, in its own unit; nil while either is not a number."
  @spec effective(map()) :: number() | nil
  def effective(row) do
    with rate when rate != nil <- rate(row),
         volume when volume != nil <- volume(row),
         do: rate * volume
  end

  @doc "Requests a second of a sent request; nil while its numbers are not numbers."
  @spec per_second(map()) :: float() | nil
  def per_second(row) do
    with effective when effective != nil <- effective(row),
         do: Rows.per_second(%{"rate" => effective, "volume" => 1, "per" => row.per})
  end

  @doc """
  How many requests a sent request makes in `seconds`, rounded up as the run
  plans them (`Simulator.Results`); nil while its numbers are not numbers.
  """
  @spec to_send(map(), pos_integer()) :: non_neg_integer() | nil
  def to_send(row, seconds) do
    with per_second when per_second != nil <- per_second(row), do: ceil(per_second * seconds)
  end

  @doc "`to_send/2` of them all; one whose numbers are not numbers counts as none."
  @spec total_to_send(t(), pos_integer()) :: non_neg_integer()
  def total_to_send(form, seconds),
    do: form.sends |> Enum.map(&(to_send(&1, seconds) || 0)) |> Enum.sum()

  @doc "Requests a second of them all; one whose numbers are not numbers counts as none."
  @spec total_per_second(t()) :: float()
  def total_per_second(form),
    do: form.sends |> Enum.map(&(per_second(&1) || 0)) |> Enum.sum() |> Kernel./(1)

  # -- what a run would meet -------------------------------------------------

  @doc """
  Where the requests go that no rule covers, `%{host:, method:, count:}`.
  `requests` says each saved request's method and host. A rule covers one
  when its host does, unless a condition on the method alone rules it out;
  `method` is set then. Other conditions cannot be judged by what the page
  knows of a request, and count as holding.
  """
  @spec uncovered(t(), %{optional(String.t()) => map()}) :: [
          %{host: String.t(), method: String.t() | nil, count: pos_integer()}
        ]
  def uncovered(form, requests) do
    sent =
      for row <- form.sends,
          (per_second(row) || 0) > 0,
          %{host: host, method: method} when is_binary(host) <- [requests[row.saved_request_id]],
          do: {host, method}

    form.rules
    |> Enum.flat_map(fn rule ->
      case parsed_host(rule) do
        nil -> []
        host -> [{host, conditions(rule)}]
      end
    end)
    |> Rules.uncovered(sent)
  end

  @doc "The saved requests that are sent and go to `place`, one of `uncovered/2`'s."
  @spec sent_to(t(), %{optional(String.t()) => map()}, map()) :: [String.t()]
  def sent_to(form, requests, place) do
    for(
      row <- form.sends,
      (per_second(row) || 0) > 0,
      %{host: host, method: method} <- [requests[row.saved_request_id]],
      host == place.host and place.method in [nil, method],
      do: row.saved_request_id
    )
    |> Enum.uniq()
  end

  @doc """
  The form with a rule added last for the calls to `host` that `conditions`
  hold for, answered by the mocks `mock_ids`, and the rule's key.
  """
  @spec add_rule(t(), String.t(), %{String.t() => map()}, [String.t()]) :: {t(), String.t()}
  def add_rule(form, host, conditions, mock_ids) do
    {form, key} = add_rule(form)
    rule = &%{&1 | host: host, conditions: conditions, mock_ids: mock_ids}
    {update_rule(form, key, rule), key}
  end

  @doc """
  Whether the tenant's allowed `hosts` (`Simulator.Hosts`) let a rule's calls
  through: `{:allowed, max_per_second}`, `:not_allowed`, or `:some` for a rule
  that matches more hosts than those allowed. nil for a host not typed yet.
  """
  @spec reach(map(), [Hosts.host()]) ::
          {:allowed, pos_integer() | nil} | :some | :not_allowed | nil
  def reach(rule, hosts) do
    case parsed_host(rule) do
      nil -> nil
      parsed -> Hosts.reach(hosts, parsed)
    end
  end

  defp parsed_host(%{any_host: true}), do: :any

  defp parsed_host(%{host: host}) do
    with false <- host_error(host) != nil,
         {:ok, parsed} <- HostPattern.parse(host) do
      parsed
    else
      _not_a_host -> nil
    end
  end
end
