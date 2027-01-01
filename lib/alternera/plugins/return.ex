defmodule Alternera.Plugins.Return do
  @moduledoc """
  Ends a called pipeline's flow with a result (spec 056 S4, FR-062):

      %{"from" => %{"in" => "steps", "id" => "canonical", "output" => "body"}}
      %{"value" => "part ${input.item_number}"}

  One of the two: `from`, a location read as a step's source is
  (`Plugin.Location`), or `value`, a template (`Plugin.Template`). The
  value becomes the result of the Call step that runs the pipeline (its
  `body` output, `Constructs.Call`), and the steps after Return do not run:
  not the rest of its section, nor the sections after it.

  In a pipeline that is not being called, Return ends the walk of the
  flow's current side, as falling off its end does: in Before the pivot
  still runs; among an Implementation's own steps the response is what
  the steps before it wrote. Its value is not used there, and the save
  warns about it (`Changes.ValidateSections`).

  It ends the walk wherever the walk reaches it, in either phase of its
  section (`any_phase: true`), like Fail. It is written as `call/3`: its
  schema's roles (`from` a location, `value` a plain template) give its
  `Plugin.Signature`, and a `from` on its side's own body places it in
  that body's phase.
  """

  use Alternera.Plugin,
    id: "return",
    docs: "return/docs/user.md",
    directional: true,
    name: "Return",
    description:
      "Ends a called pipeline's flow: its value (a template, or a place it reads) is the result of the Call step that ran the pipeline. Outside a call it ends the current side's steps.",
    any_phase: true,
    exchange: true,
    settings: :cast,
    inline: true

  alias Alternera.Plugin.Inputs
  alias Alternera.Plugin.Location
  alias Alternera.Plugin.SettingError

  @max_value_bytes 8_000

  # The schema checks the keys, the direction and the place `from` reads
  # (`locations`), and the value's size. One of the two is hand-written: an
  # empty value is a result, which a rule would count as unset.
  @impl true
  def settings_opts(%{values: values, direction: direction, locations: locations, raw: raw}) do
    direction = direction || :request

    # The cast drops an empty configurable value, but an empty body is a
    # body: a stored `"value" => ""` returns nothing, as it always has.
    values =
      case raw do
        %{"value" => ""} -> Map.put_new(values, "value", "")
        _other -> values
      end

    case values do
      %{"from" => _from, "value" => _value} ->
        {:error, [SettingError.new(["value"], "from and value cannot be set together")]}

      %{"from" => _from} ->
        {:ok, %{from: Map.fetch!(locations, ["from"]), value: nil, direction: direction}}

      %{"value" => value} ->
        {:ok, %{from: nil, value: value, direction: direction}}

      _neither ->
        {:error, [SettingError.new(["from"], "from or value is required")]}
    end
  end

  # `{:return, value}`: the runner ends the walk with it (`Pipelines.Runner`).
  @impl true
  def call(inputs, %{from: %{} = from}, _context) do
    case Inputs.read(inputs, from) do
      {:ok, value} ->
        {:return, value}

      :missing ->
        {:return, nil}

      {:error, reason} ->
        {:error, "unavailable", "Return could not read the #{Location.describe(from)}: #{reason}"}
    end
  end

  # The result may reach the client (a Call that answers with it): plain
  # variables only, never a secret, as a Fail message (`secrecy: :plain`).
  def call(inputs, %{value: _template}, _context),
    do: {:return, Inputs.resolve(inputs, ["value"])}

  @impl true
  def editor, do: {:builtin, :return}

  @impl true
  def settings_schema do
    [
      %{
        key: "direction",
        type: :direction,
        required: false,
        default: "request",
        allows: [:request, :response, :answer],
        description:
          "The message the step reads from, from its section; an Implementation's (answer) reads the request and what its steps wrote."
      },
      Map.put(
        Location.schema_field(
          "from",
          "The place whose value is the result, instead of `value`.",
          false
        ),
        :role,
        :location
      ),
      %{
        key: "value",
        type: :string,
        role: :template,
        secrecy: :plain,
        template_label: "value",
        required: false,
        max_length: @max_value_bytes,
        description:
          "The result as a template (`${input.<name>}`, `${steps.<id>.<output>}`, `${var.<name>}`, …), instead of `from`; at most #{@max_value_bytes} bytes."
      }
    ]
  end

  @impl true
  def describe(%{"from" => %{} = from}) do
    case Location.parse(from) do
      {:ok, location} -> "Returns the #{Location.describe(location)}"
      {:error, _message} -> "Returns a value"
    end
  end

  def describe(%{"value" => value}) when is_binary(value), do: "Returns #{value}"
  def describe(_settings), do: "Returns"

  # Reading its `from` location can fail.
  @impl true
  def raises(%{"from" => _from}), do: ["unavailable"]
  def raises(_settings), do: []
end
