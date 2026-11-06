defmodule AlterneraProxy.Plugins.Set do
  @moduledoc """
  Sets values: each row of the step writes one place of the exchange, from
  another place or from a value held in the step. Changing a value's text
  or shape is a Transform's or a Script's.

      %{"direction" => "request",
        "values" => [
          %{"to" => %{"in" => "request_body", "path" => "user.id"},
            "from" => %{"in" => "request_headers", "name" => "X-User-Id"},
            "default" => "anonymous"},
          %{"to" => %{"in" => "request_headers", "name" => "X-Env"}, "value" => "staging"},
          %{"to" => %{"in" => "vars", "name" => "limits"}, "value" => %{"per_minute" => 60}}
        ]}

  `to` and `from` are `Plugin.Location`s, held to what the direction may
  write and read. A row has `from` or `value`. A `value`, and a `default`
  (a `from` row's, written when there is nothing to read), is a template
  when it is text (`Plugin.Template`) and is written as it is otherwise;
  null is no value, and refused.

  ## Order

  Rows run in order and each sees what the rows before it wrote, so the
  step keeps a copy of its view, written with `Location.write/3`, and the
  runner makes the real writes when the phase returns
  (`AlterneraProxy.Plugin`'s "The exchange"). The copy leaves the variable
  size out (`@unchecked`): the view a step is handed has no limits, and the
  runner holds the writes to the tenant's. A write the copy refuses ends
  the rows there, and the runner's own refusal of it fails the step with
  nothing written.

  A row with nothing to read and no `default` fails the step with
  `missing_value`, one whose `from` cannot be read (a body that is not
  JSON) with `unreadable_value` (`raises/1` names them while a row may),
  and none of its rows take effect; the step's On failure
  decides whether the pipeline goes on: a new step starts with go on
  (`on_error/0`), one stored without a policy fails. A row with a
  `default` writes it instead and never
  fails.

  A header copied to a variable, a context name or an outer pipeline
  parameter keeps its masking: the summary marks it (`header_vars`,
  `Location.mark_key/1`, `Pipelines.StepVars`), and a variable must be a
  whole one, as for a To row (`Plugin.Targets`).

  ## Phases

  A step with a row that reads or writes its direction's own body runs in
  that body phase, all its rows with it, on the same terms as a Transform:
  a body the proxy does not hold is handled by the pipeline's over-limit
  setting, for the whole step. Any other step runs
  in the head phase of its direction. A body phase cannot write the query
  or the response status, whose line of the message is settled by then
  (`Pipelines.Runner`), so `init/1` refuses a step that would.

  A value may name a secret on either side, as a Transform's may
  (`templates/1`): it reaches an upstream resolved and a client as written.
  """

  use AlterneraProxy.Plugin,
    id: "set",
    docs: "set/docs/user.md",
    directional: true,
    name: "Set",
    description:
      "Sets values: each row writes a header, a query parameter, a body or a body field, a variable or the response status, from another place or from a value of its own.",
    feature: nil

  @behaviour AlterneraProxy.Plugin.Provisional.Editing

  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugin.Template
  alias AlterneraProxy.Plugins.Set.Editor

  @keys ~w(direction values)
  @row_keys ~w(to from value default)
  @max_rows 64
  @max_value_bytes 65_536
  # Above any real limit: only the runner's write holds a variable to one.
  @unchecked 1_152_921_504_606_846_976

  @impl true
  def init(settings) when is_map(settings) do
    with :ok <- known_keys(settings),
         {:ok, direction, access} <- direction(Map.get(settings, "direction")),
         {:ok, rows} <- rows(Map.get(settings, "values", []), access),
         opts = %{direction: direction, answer?: access == :answer, rows: rows},
         :ok <- fits_phase(opts) do
      {:ok, opts}
    else
      {:error, message} -> {:error, [message]}
    end
  end

  def init(_settings), do: {:error, ["Set settings must be an object"]}

  defp known_keys(settings) do
    case Enum.map(Map.keys(settings), &to_string/1) -- @keys do
      [] -> :ok
      unknown -> {:error, "unknown Set setting(s): #{Enum.join(Enum.sort(unknown), ", ")}"}
    end
  end

  defp direction(nil), do: {:error, "a Set step needs a direction (its section gives it)"}

  defp direction(raw) do
    case Location.direction(raw) do
      {:ok, :answer} -> {:ok, :request, :answer}
      {:ok, direction} -> {:ok, direction, direction}
      {:error, message} -> {:error, "Set: #{message}"}
    end
  end

  defp rows(rows, _access) when is_list(rows) and length(rows) > @max_rows,
    do: {:error, "a Set step holds at most #{@max_rows} values"}

  defp rows(rows, access) when is_list(rows) do
    rows
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {row, index}, {:ok, parsed} ->
      case row(row, access) do
        {:ok, row} -> {:cont, {:ok, [row | parsed]}}
        {:error, message} -> {:halt, {:error, "Set value #{index}: #{message}"}}
      end
    end)
    |> case do
      {:ok, parsed} -> {:ok, Enum.reverse(parsed)}
      error -> error
    end
  end

  defp rows(_rows, _access), do: {:error, "the values of a Set step are a list"}

  defp row(%{} = row, access) do
    with :ok <- row_keys(row),
         {:ok, to} <- to(Map.get(row, "to"), access),
         {:ok, source} <- source(row, access),
         :ok <- markable(to, source) do
      {:ok, Map.put(source, :to, to)}
    end
  end

  defp row(_row, _access), do: {:error, "it is not an object"}

  # A variable holding a header is masked as that header, whole
  # (`Pipelines.StepVars`), so a header takes all of one, as a To row's does.
  defp markable(%{in: :vars, path: [_ | _]} = to, %{from: %{in: kind}})
       when kind in [:request_headers, :response_headers],
       do: {:error, "a header goes to a whole variable, not the #{Location.describe(to)}"}

  defp markable(_to, _source), do: :ok

  defp row_keys(row) do
    case Enum.map(Map.keys(row), &to_string/1) -- @row_keys do
      [] -> :ok
      unknown -> {:error, "unknown setting(s) #{Enum.join(Enum.sort(unknown), ", ")}"}
    end
  end

  defp to(nil, _access), do: {:error, "it says nowhere to write (to)"}

  defp to(to, access) do
    with {:ok, location} <- Location.parse(to),
         :ok <- Location.allowed(location, access, :write) do
      {:ok, location}
    end
  end

  defp source(%{"from" => _from, "value" => _value}, _access),
    do: {:error, "it takes from or value, not both"}

  defp source(%{"default" => _default} = row, _access) when not is_map_key(row, "from"),
    do: {:error, "only a from takes a default"}

  defp source(%{"from" => from} = row, access) do
    with {:ok, location} <- Location.parse(from),
         :ok <- Location.allowed(location, access, :read),
         {:ok, default} <- default(row) do
      {:ok, %{from: location, value: nil, default: default}}
    end
  end

  defp source(%{"value" => value}, _access) do
    with {:ok, value} <- literal(value, "value") do
      {:ok, %{from: nil, value: value, default: nil}}
    end
  end

  defp source(_row, _access), do: {:error, "it needs from (a place) or value"}

  defp default(%{"default" => default}), do: literal(default, "default")
  defp default(_row), do: {:ok, nil}

  defp literal(nil, key), do: {:error, "the #{key} is null, which is no value"}

  defp literal(value, key) when is_binary(value) do
    if byte_size(value) > @max_value_bytes,
      do: {:error, "the #{key} is over #{@max_value_bytes} bytes"},
      else: {:ok, {:template, value}}
  end

  defp literal(value, key) do
    case Jason.encode(value) do
      {:ok, text} when byte_size(text) > @max_value_bytes ->
        {:error, "the #{key} is over #{@max_value_bytes} bytes"}

      {:ok, _text} ->
        {:ok, {:json, value}}

      {:error, _reason} ->
        {:error, "the #{key} must be text or JSON"}
    end
  end

  defp fits_phase(%{direction: direction, rows: rows} = opts) do
    if body_step?(opts) do
      rows
      |> Enum.with_index(1)
      |> Enum.find(fn {row, _index} -> settled?(row.to, direction) end)
      |> case do
        nil ->
          :ok

        {row, index} ->
          {:error,
           "Set value #{index}: the #{Location.describe(row.to)} cannot be written in a step " <>
             "with a value on the body, which runs after it is settled; give it a step of its own"}
      end
    else
      :ok
    end
  end

  # What a body phase cannot write (`Pipelines.Runner`'s `write_one/5`).
  defp settled?(%{in: :query}, :request), do: true
  defp settled?(%{in: :response_status}, :response), do: true
  defp settled?(_location, _direction), do: false

  defp own_body(direction), do: Location.own_body(direction)

  defp body_step?(%{direction: direction, rows: rows}) do
    own = own_body(direction)
    Enum.any?(rows, &(Location.body(&1.to) == own or read_body(&1) == own))
  end

  defp read_body(%{from: nil}), do: nil
  defp read_body(%{from: from}), do: Location.body(from)

  @impl true
  def requirements(%{rows: []}), do: []

  def requirements(%{direction: direction} = opts) do
    if body_step?(opts), do: [own_body(direction)], else: [direction]
  end

  @impl true
  def exchange?(_opts), do: true

  @impl true
  def stoppable?(_opts), do: false

  # A step that writes only exchange-level data (variables, outer pipeline
  # parameters, as a Script's `neutral?/1` counts them) and touches no body
  # can run in either phase of its side.
  @impl true
  def neutral?(%{direction: direction, rows: rows} = opts),
    do:
      rows != [] and requirements(opts) == [direction] and
        Enum.all?(rows, &(&1.to.in in [:vars, :outer]))

  # A head step that reads a step output or a variable runs after the body
  # step before it. An Implementation's own steps may also write the response they
  # make, which is sent only when the request side ends.
  @impl true
  def follows?(%{direction: direction, rows: rows} = opts) do
    Enum.any?(rows, &reads_earlier_step?/1) and
      (neutral?(opts) or
         (requirements(opts) == [direction] and opts.answer? and
            Enum.all?(rows, &Location.answer_write?(&1.to))))
  end

  defp reads_earlier_step?(%{from: %{in: kind}}) when kind in [:steps, :vars], do: true

  defp reads_earlier_step?(%{value: value, default: default}),
    do: Enum.any?([value, default], &earlier_template?/1)

  defp earlier_template?({:template, text}),
    do: String.contains?(text, "${steps.") or String.contains?(text, "${var.")

  defp earlier_template?(_literal), do: false

  @impl true
  def keeps_request_body?(%{direction: :response, rows: rows}),
    do: Enum.any?(rows, &(read_body(&1) == :request_body))

  def keeps_request_body?(_opts), do: false

  @impl true
  def request(request, opts, context), do: head(request, opts, context)

  @impl true
  def response(response, opts, context), do: head(response, opts, context)

  @impl true
  def request_body(body, opts, context), do: body(body, opts, context)

  @impl true
  def response_body(body, opts, context), do: body(body, opts, context)

  defp head(message, opts, context) do
    case run(opts, context) do
      {:ok, writes, summary} -> {:cont, message, %{summary: summary, writes: writes}}
      {failure, reason} -> missing(failure, reason)
    end
  end

  defp body(body, opts, context) do
    case run(opts, context) do
      {:ok, writes, summary} -> {:ok, body, summary, %{writes: writes}}
      {failure, reason} -> missing(failure, reason)
    end
  end

  # A From row with nothing to read (`missing_value`), or whose source
  # cannot be read as the row asks (`unreadable_value`: a body that is not
  # JSON, a path through a value that is not an object), and no If missing
  # fails the step; its On failure decides whether the pipeline goes on.
  defp missing(:missing, reason), do: {:error, "missing_value", "Set: #{reason}"}
  defp missing(:unreadable, reason), do: {:error, "unreadable_value", "Set: #{reason}"}

  defp run(%{rows: rows}, context) do
    view =
      (Map.get(context, :view) || Location.empty_view())
      |> Map.put(:limits, %{var_bytes: @unchecked})

    rows
    |> Enum.reduce_while({:ok, view, []}, fn row, {:ok, view, writes} ->
      case value(row, view) do
        {:ok, value} -> written(row.to, value, view, writes)
        {failure, reason} -> {:halt, {failure, reason}}
      end
    end)
    |> case do
      {:ok, _view, writes} ->
        writes = Enum.reverse(writes)
        {:ok, writes, summary(rows, writes)}

      failed ->
        failed
    end
  end

  defp written(to, value, view, writes) do
    case Location.write(to, value, view) do
      {:ok, view} -> {:cont, {:ok, view, [{to, value} | writes]}}
      {:error, _reason} -> {:halt, {:ok, view, [{to, value} | writes]}}
    end
  end

  defp summary(rows, writes) do
    summary = %{set: Enum.map(writes, fn {to, _value} -> Location.describe(to) end)}

    case header_marks(rows) do
      marks when marks == %{} -> summary
      marks -> Map.put(summary, :header_vars, marks)
    end
  end

  # The variables, context names and outer pipeline parameters a header
  # row writes, marked so the recording and the masking treat them as that
  # header (`Pipelines.StepVars`).
  defp header_marks(rows) do
    for %{to: %{in: target} = to, from: %{in: kind, name: name}} <- rows,
        kind in [:request_headers, :response_headers],
        target in [:vars, :context, :outer],
        into: %{},
        do: {Location.mark_key(to), if(name, do: String.downcase(name), else: "*")}
  end

  defp value(%{from: nil, value: value}, view), do: {:ok, resolved(value, view)}

  defp value(%{from: from, default: default}, view) do
    case Location.read(from, view) do
      {:ok, value} when not is_nil(value) ->
        {:ok, value}

      {:error, reason} ->
        or_default(
          default,
          view,
          {:unreadable, "the #{Location.describe(from)} cannot be read: #{reason}"}
        )

      _nothing ->
        or_default(default, view, {:missing, "the #{Location.describe(from)} is not there"})
    end
  end

  defp or_default(nil, _view, failure), do: failure
  defp or_default(default, view, _failure), do: {:ok, resolved(default, view)}

  # An unresolved reference raises (`Plugin.UnresolvedVariableError`), which
  # fails the step, as in a Transform.
  defp resolved({:template, text}, view), do: Template.resolve(text, view)
  defp resolved({:json, value}, _view), do: value

  # Secrets on both sides, as a Transform's values: see the module doc.
  @impl true
  def templates(settings) when is_map(settings) do
    for %{} = row <- List.wrap(Map.get(settings, "values")),
        key <- ["value", "default"],
        value = Map.get(row, key),
        is_binary(value),
        do: {value, :secret}
  end

  def templates(_settings), do: []

  @impl true
  def exchange_templates(settings) when is_map(settings) do
    for {%{} = row, index} <- Enum.with_index(List.wrap(Map.get(settings, "values")), 1),
        {key, label} <- [{"value", ""}, {"default", " (default)"}],
        value = Map.get(row, key),
        is_binary(value),
        do: {"Set value #{index}#{label}", value}
  end

  def exchange_templates(_settings), do: []

  @impl true
  def editor, do: Editor

  @impl AlterneraProxy.Plugin.Provisional.Editing
  def initial_settings(_side), do: %{"values" => []}

  @impl AlterneraProxy.Plugin.Provisional.Editing
  def configuration_toggle?, do: true

  @impl true
  def settings_schema do
    [
      %{
        key: "values",
        type: :list,
        required: true,
        description:
          "The values to set, in order; each row sees what the rows before it wrote. At most " <>
            "#{@max_rows} rows. A step with a row on its own body cannot write the query or the " <>
            "response status.",
        item: %{fields: row_schema()}
      }
    ]
  end

  defp row_schema do
    [
      Location.schema_field("to", "The place to write."),
      Location.schema_field("from", "The place to read, instead of `value`.", false),
      %{
        key: "value",
        type: :string,
        required: false,
        description:
          "The value instead of `from`: text is a template, any other JSON is written as it " <>
            "is. At most #{@max_value_bytes} bytes."
      },
      %{
        key: "default",
        type: :string,
        required: false,
        description:
          "With `from`, written when there is nothing to read; the same forms as `value`."
      }
    ]
  end

  @impl true
  def describe(%{"values" => [row]}), do: describe_row(row)

  def describe(%{"values" => [_ | _] = rows}), do: "Set #{length(rows)} values"
  def describe(_settings), do: "Sets nothing"

  defp describe_row(%{"to" => to} = row) do
    case Location.parse(to) do
      {:ok, location} -> "Set the #{Location.describe(location)}#{described_source(row)}"
      {:error, _message} -> "Set a value"
    end
  end

  defp describe_row(_row), do: "Set a value"

  defp described_source(%{"from" => from}) do
    case Location.parse(from) do
      {:ok, location} -> " from the #{Location.describe(location)}"
      {:error, _message} -> ""
    end
  end

  defp described_source(%{"value" => value}) when is_binary(value), do: " to #{value}"
  defp described_source(_row), do: ""

  # A From row without If missing fails with `missing_value` when it has
  # nothing to read, and with `unreadable_value` when it reads a body or a
  # path in a value, which may not parse; what is wrong with its settings
  # the save refuses.
  # A value that is not there is routine: a new Set step starts with go on
  # (`Step.initial_policy/1`), stored with it.
  @impl true
  def on_error, do: :continue

  @impl true
  def raises(settings) when is_map(settings) do
    rows = Enum.filter(List.wrap(Map.get(settings, "values")), &may_miss?/1)

    cond do
      rows == [] -> []
      Enum.any?(rows, &parses?/1) -> ["missing_value", "unreadable_value"]
      true -> ["missing_value"]
    end
  end

  def raises(_settings), do: []

  defp may_miss?(%{"from" => %{}} = row), do: Map.get(row, "default") == nil
  defp may_miss?(_row), do: false

  # A body, or a path inside a value, is read by parsing it.
  defp parses?(%{"from" => %{"in" => kind}}) when kind in ["request_body", "response_body"],
    do: true

  defp parses?(%{"from" => %{"path" => path}}) when is_binary(path) and path != "", do: true
  defp parses?(_row), do: false
end
