defmodule AlterneraProxy.Plugins.Return do
  @moduledoc """
  Ends a called pipeline's flow with a result (spec 056 S4, FR-062):

      %{"from" => %{"in" => "steps", "id" => "canonical", "output" => "body"}}
      %{"value" => "part ${input.item_number}"}

  One of the two: `from`, a location read as a step's source is
  (`Plugin.Location`), or `value`, a template (`Plugin.Template`). The
  value becomes the result of the Call step that runs the pipeline (its
  `body` output, `Plugins.Call`), and the steps after Return do not run:
  not the rest of its section, nor the sections after it.

  In a pipeline that is not being called, Return ends the walk of the
  flow's current side, as falling off its end does: in Before the pivot
  still runs; among an Implementation's own steps the response is what
  the steps before it wrote. Its value is not used there, and the save
  warns about it (`Changes.ValidateSections`).

  It ends the walk wherever the walk reaches it, in either phase of its
  section (`any_phase?/1`), like Fail.
  """

  use AlterneraProxy.Plugin,
    id: "return",
    docs: "return/docs/user.md",
    directional: true,
    name: "Return",
    description:
      "Ends a called pipeline's flow: its value (a template, or a place it reads) is the result of the Call step that ran the pipeline. Outside a call it ends the current side's steps.",
    feature: nil

  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugin.Template

  @keys ~w(from value direction)
  @max_value_bytes 8_000

  @impl true
  def init(settings) when is_map(settings) do
    direction =
      case Location.direction(Map.get(settings, "direction", "request")) do
        {:ok, direction} -> direction
        {:error, _message} -> :request
      end

    with :ok <- known_keys(settings),
         {:ok, source} <- source(settings, direction) do
      {:ok, Map.put(source, :direction, direction)}
    else
      {:error, message} -> {:error, [message]}
    end
  end

  def init(_settings), do: {:error, ["Return settings must be an object"]}

  defp known_keys(settings) do
    case Enum.map(Map.keys(settings), &to_string/1) -- @keys do
      [] -> :ok
      unknown -> {:error, "unknown Return setting(s): #{Enum.join(Enum.sort(unknown), ", ")}"}
    end
  end

  defp source(%{"from" => _from, "value" => _value}, _direction),
    do: {:error, "Return takes from or value, not both"}

  defp source(%{"from" => from}, direction) do
    with {:ok, location} <- Location.parse(from),
         :ok <- Location.allowed(location, direction, :read) do
      {:ok, %{from: location, value: nil}}
    else
      {:error, message} -> {:error, "Return from: #{message}"}
    end
  end

  defp source(%{"value" => value}, _direction)
       when is_binary(value) and byte_size(value) <= @max_value_bytes,
       do: {:ok, %{from: nil, value: value}}

  defp source(%{"value" => value}, _direction) when is_binary(value),
    do: {:error, "the value is over #{@max_value_bytes} bytes"}

  defp source(%{"value" => _value}, _direction),
    do: {:error, "the value must be text (a template)"}

  defp source(_settings, _direction),
    do: {:error, "Return needs from (a place) or value (a template)"}

  # A body it reads is held: the step runs in that body's phase.
  @impl true
  def requirements(%{from: %{} = from}) do
    case Location.body(from) do
      nil -> [:request, :response]
      body -> [body]
    end
  end

  def requirements(_opts), do: [:request, :response]

  @impl true
  def exchange?(_opts), do: true

  @impl true
  def any_phase?(_opts), do: true

  @impl true
  def stoppable?(_opts), do: false

  @impl true
  def request(_request, opts, context), do: result(opts, context)

  @impl true
  def response(_response, opts, context), do: result(opts, context)

  @impl true
  def request_body(_body, opts, context), do: result(opts, context)

  @impl true
  def response_body(_body, opts, context), do: result(opts, context)

  # `{:return, value}`: the runner ends the walk with it (`Pipelines.Runner`).
  defp result(%{from: %{} = from}, context) do
    view = Map.get(context, :view) || Location.empty_view()

    case Location.read(from, view) do
      {:ok, value} ->
        {:return, value}

      :missing ->
        {:return, nil}

      {:error, reason} ->
        {:error, "unavailable", "Return could not read the #{Location.describe(from)}: #{reason}"}
    end
  end

  defp result(%{value: template}, context) do
    view = Map.get(context, :view) || Location.empty_view()
    # The result may reach the client (a Call that answers with it): plain
    # variables only, never a secret, as a Fail message.
    {:return, Template.resolve(template, view, allow_secret?: false)}
  end

  @impl true
  def templates(%{"value" => value}) when is_binary(value), do: [{value, :plain}]
  def templates(_settings), do: []

  @impl true
  def exchange_templates(%{"value" => value}) when is_binary(value), do: [{"value", value}]
  def exchange_templates(_settings), do: []

  @impl true
  def editor, do: {:builtin, :return}

  @impl true
  def settings_schema do
    [
      Location.schema_field(
        "from",
        "The place whose value is the result, instead of `value`.",
        false
      ),
      %{
        key: "value",
        type: :string,
        required: false,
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
