defmodule Alternera.Plugins.Set do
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

  Set is written as `call/3` (`Alternera.Plugin`'s shapes): its
  schema's roles (`to` a target, `from` a location, `value` and `default`
  templates) give its `Plugin.Signature`, from which `Plugin.CallAdapter`
  answers its phase, `neutral?`, `follows?`, `keeps_request_body?`,
  `templates/1`, `exchange_templates/1` and the parts it writes.

  Rows run in order and each sees what the rows before it wrote: a row's
  write goes into the step's inputs (`Plugin.Inputs.with_write/3`), and
  the runner makes the real writes when the phase returns
  (`Alternera.Plugin`'s "The exchange"). The inputs hold no variable
  to a size: the runner holds the writes to the tenant's. A write the
  inputs refuse ends the rows there, and the runner's own refusal of it
  fails the step with nothing written.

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
  (`templates/1`, every template field of the schema is `:secret`): it
  reaches an upstream resolved and a client as written.
  """

  use Alternera.Plugin,
    id: "set",
    docs: "set/docs/user.md",
    directional: true,
    name: "Set",
    description:
      "Sets values: each row writes a header, a query parameter, a body or a body field, a variable or the response status, from another place or from a value of its own.",
    settings: :cast,
    inline: true

  @behaviour Alternera.Plugin.Provisional.Editing

  alias Alternera.Plugin.Inputs
  alias Alternera.Plugin.Location
  alias Alternera.Plugin.SettingError
  alias Alternera.Plugin.Settings
  alias Alternera.Plugins.Set.Editor

  @max_rows 64
  @max_value_bytes 65_536
  # Measured with `Plugin.Provisional.HeapPeak` on 8 MB of JSON objects: a
  # row on a body path parses the body, at 12 times it. The runner claims
  # this much before the step runs (`Plugin.memory_factor/1`).
  @impl true
  def memory_factor(_settings), do: 14

  # The schema checks the rows' keys, their places against the direction,
  # their values' JSON and size, and the row count. Left here: a row's
  # `from` or `value` (by key, since an empty text, list or object is a
  # value to write, which a rule would count as unset), a header that goes
  # to a whole variable, and what a body phase cannot write. An
  # Implementation of own steps (`answer`) runs on the request and may
  # write the response its flow makes.
  # A row is named by its stored index (`Settings.rows/2`): a lenient load
  # keeps only the rows it can use, at their stored places.
  @impl true
  def settings_opts(%{direction: direction, side: side, locations: locations} = cast) do
    with {:ok, indexed} <- rows(Settings.rows(cast, ["values"]), locations),
         :ok <- fits_phase(side, indexed) do
      {:ok,
       %{direction: side, answer?: direction == :answer, rows: Enum.map(indexed, &elem(&1, 0))}}
    end
  end

  defp rows(rows, locations) do
    {parsed, errors} =
      Enum.reduce(rows, {[], []}, fn {row, index}, {parsed, errors} ->
        case row(row, index, locations) do
          {:ok, row} -> {[{row, index} | parsed], errors}
          {:error, error} -> {parsed, [error | errors]}
        end
      end)

    if errors == [], do: {:ok, Enum.reverse(parsed)}, else: {:error, Enum.reverse(errors)}
  end

  defp row(row, index, locations) do
    at = ["values", index]
    to = Map.fetch!(locations, at ++ ["to"])

    with {:ok, source} <- source(row, at, locations),
         :ok <- markable(to, source, at) do
      {:ok, source |> Map.put(:to, to) |> template_paths(index)}
    end
  end

  defp source(%{"from" => _from, "value" => _value}, at, _locations),
    do: {:error, SettingError.new(at ++ ["value"], "from and value cannot be set together")}

  defp source(%{"default" => _default} = row, at, _locations) when not is_map_key(row, "from"),
    do: {:error, SettingError.new(at ++ ["default"], "default needs from")}

  defp source(%{"from" => _from} = row, at, locations),
    do:
      {:ok,
       %{
         from: Map.fetch!(locations, at ++ ["from"]),
         value: nil,
         default: literal(Map.get(row, "default"))
       }}

  defp source(%{"value" => value}, _at, _locations),
    do: {:ok, %{from: nil, value: literal(value), default: nil}}

  defp source(_row, at, _locations),
    do: {:error, SettingError.new(at ++ ["from"], "from or value is required")}

  # Text is a template; any other JSON is written as it is.
  defp literal(nil), do: nil
  defp literal(value) when is_binary(value), do: {:template, value}
  defp literal(value), do: {:json, value}

  # A template is resolved by its settings path (`Inputs.resolve/2`), where
  # the signature holds its text and secrecy.
  defp template_paths(row, index) do
    row
    |> Map.update!(:value, &template_at(&1, ["values", index, "value"]))
    |> Map.update!(:default, &template_at(&1, ["values", index, "default"]))
  end

  defp template_at({:template, _text}, at), do: {:template, at}
  defp template_at(other, _at), do: other

  # A variable holding a header is masked as that header, whole
  # (`Pipelines.StepVars`), so a header takes all of one, as a To row's does.
  defp markable(%{in: :vars, path: [_ | _]} = to, %{from: %{in: kind}}, at)
       when kind in [:request_headers, :response_headers],
       do:
         {:error,
          SettingError.new(
            at ++ ["to"],
            "a header goes to a whole variable, not the #{Location.describe(to)}"
          )}

  defp markable(_to, _source, _at), do: :ok

  defp fits_phase(direction, indexed) do
    rows = Enum.map(indexed, &elem(&1, 0))

    if body_step?(%{direction: direction, rows: rows}) do
      indexed
      |> Enum.find(fn {row, _index} -> settled?(row.to, direction) end)
      |> case do
        nil ->
          :ok

        {row, index} ->
          {:error,
           [
             SettingError.new(
               ["values", index, "to"],
               "the #{Location.describe(row.to)} cannot be written in a step " <>
                 "with a value on the body, which runs after it is settled; give it a step of its own"
             )
           ]}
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

  # A From row with nothing to read (`missing_value`), or whose source
  # cannot be read as the row asks (`unreadable_value`: a body that is not
  # JSON, a path through a value that is not an object), and no If missing
  # fails the step; its On failure decides whether the pipeline goes on.
  defp missing(:missing, reason), do: {:error, "missing_value", "Set: #{reason}"}
  defp missing(:unreadable, reason), do: {:error, "unreadable_value", "Set: #{reason}"}

  # Rows run in order on the step's inputs; a row's write is put in them
  # (`Inputs.with_write/3`) so the rows after it read it, and the inputs
  # are returned: they hold the step's writes, which the runner adopts. A
  # row whose write the inputs refuse does not stop the rows: the step's
  # view can refuse what the runner's accepts (a header of a head the view
  # does not hold, the body's Content-Type the runner keeps itself), so
  # every row still runs, the rows after it reading the inputs without
  # that write, and the writes, all of them in order, are returned
  # instead, for the runner to write or to refuse with its own message.
  @impl true
  def call(inputs, %{rows: rows}, _context) do
    rows
    |> Enum.reduce_while({:ok, inputs, [], false}, fn row, {:ok, inputs, writes, refused?} ->
      case value(row, inputs) do
        {:ok, value} -> {:cont, written(row.to, value, inputs, writes, refused?)}
        {failure, reason} -> {:halt, {failure, reason}}
      end
    end)
    |> case do
      {:ok, inputs, writes, false} ->
        {:ok, inputs, summary(rows, Enum.reverse(writes))}

      {:ok, _inputs, writes, true} ->
        writes = Enum.reverse(writes)
        {:ok, writes, summary(rows, writes)}

      {failure, reason} ->
        missing(failure, reason)
    end
  end

  defp written(to, value, inputs, writes, refused?) do
    case Inputs.with_write(inputs, to, value) do
      {:ok, inputs} -> {:ok, inputs, [{to, value} | writes], refused?}
      {:error, _reason} -> {:ok, inputs, [{to, value} | writes], true}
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

  defp value(%{from: nil, value: value}, inputs), do: {:ok, resolved(value, inputs)}

  defp value(%{from: from, default: default}, inputs) do
    case Inputs.read(inputs, from) do
      {:ok, value} when not is_nil(value) ->
        {:ok, value}

      {:error, reason} ->
        or_default(
          default,
          inputs,
          {:unreadable, "the #{Location.describe(from)} cannot be read: #{reason}"}
        )

      _nothing ->
        or_default(default, inputs, {:missing, "the #{Location.describe(from)} is not there"})
    end
  end

  defp or_default(nil, _inputs, failure), do: failure
  defp or_default(default, inputs, _failure), do: {:ok, resolved(default, inputs)}

  # An unresolved reference raises (`Plugin.UnresolvedVariableError`), which
  # fails the step, as in a Transform.
  defp resolved({:template, at}, inputs), do: Inputs.resolve(inputs, at)
  defp resolved({:json, value}, _inputs), do: value

  @impl true
  def editor, do: Editor

  @impl Alternera.Plugin.Provisional.Editing
  def initial_settings(_side), do: %{"values" => []}

  @impl Alternera.Plugin.Provisional.Editing
  def configuration_toggle?, do: true

  @impl true
  def settings_schema do
    [
      %{
        key: "direction",
        type: :direction,
        required: true,
        allows: [:request, :response, :answer],
        description:
          "The message the step works on, from its section; an Implementation's (answer) works on the request and may write the response."
      },
      %{
        key: "values",
        configurable: false,
        type: :list,
        required: false,
        default: [],
        max_items: @max_rows,
        description:
          "The values to set, in order; each row sees what the rows before it wrote. At most " <>
            "#{@max_rows} rows. A step with a row on its own body cannot write the query or the " <>
            "response status.",
        item_label: "Set value",
        item: %{fields: row_schema()}
      }
    ]
  end

  defp row_schema do
    [
      Map.put(Location.schema_field("to", "The place to write."), :role, :target),
      Map.put(
        Location.schema_field("from", "The place to read, instead of `value`.", false),
        :role,
        :location
      ),
      %{
        key: "value",
        type: :json,
        max_bytes: @max_value_bytes,
        null: false,
        role: :template,
        required: false,
        description:
          "The value instead of `from`: text is a template, any other JSON is written as it " <>
            "is. At most #{@max_value_bytes} bytes as JSON."
      },
      %{
        key: "default",
        type: :json,
        max_bytes: @max_value_bytes,
        null: false,
        role: :template,
        label_suffix: " (default)",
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
