defmodule AlterneraProxy.Plugins.Map do
  @moduledoc """
  Maps the JSON body of the request or of the response to a new shape: a
  declarative list of fields, no code. It covers renaming, projecting and
  restructuring JSON, the work a field mapping does on an integration
  platform.

      %{
        "direction" => "response",
        "each" => "resultSet1",
        "output" => "array",
        "missing" => "null",
        "fields" => [
          %{"to" => "company_code", "from" => "CompanyCode"},
          %{"to" => "source", "value" => ~s("erp")},
          %{"to" => "price.list", "from" => "ItemListPrice", "default" => "0"}
        ]
      }

  `direction` is required and picks the one body phase the step runs in.
  With `each`, the fields map every element of the array at that path
  (`""` or `"$"`: the root is the array) and `output` says whether the body
  becomes the array of mapped elements (`array`, the default) or the array
  is replaced where it stands (`in_place`). Without `each` the root object
  is mapped. A missing or null source gives null and keeps the key
  (`missing: "null"`, the default), or leaves the key
  out (`"omit"`). Settings are checked and compiled by
  `Plugins.Map.Settings`; `Plugins.Map.Mapper` runs them.

  JSON only, and the output has the input's format, so the step sets no
  `Content-Type` (a Transform's `content_type` or a Script's second
  return value does). The body is the decoded one the codec holds within
  the tenant's `body_inspect_max_bytes`, like the Transform plugin's.
  """

  use AlterneraProxy.Plugin,
    id: "map",
    directional: true,
    streams: true,
    name: "Map",
    description:
      "Maps a JSON body to a new shape with a list of fields: renames, projects and restructures without code.",
    feature: nil

  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugins.Map.Editor
  alias AlterneraProxy.Plugins.Map.Filter
  alias AlterneraProxy.Plugins.Map.Settings

  # The mapped body, which later steps read as the step's `body` output
  # (`Plugin.StepOutputs`); a Map step has no To list.
  @impl true
  def outputs do
    [
      %{
        name: "body",
        label: "Result",
        description: "The mapped body",
        kind: :body,
        keyed?: false,
        default?: true
      }
    ]
  end

  # Measured with `Plugin.Provisional.HeapPeak` on 8 MB of JSON objects: a
  # parse and a rebuild of the records peak at 13 times the body. The
  # runner claims this much before the step runs (`Plugin.memory_factor/1`).
  @impl true
  def memory_factor(_settings), do: 16

  @impl true
  def init(settings), do: Settings.init(settings)

  # `each` over the root array streams (`AlterneraProxy.Plugin.BodyFilter`):
  # `Plugins.Map.Filter` maps each element as it completes, so the body is
  # never held; memory is bounded by the largest element. Any other setting
  # holds, and the filter maps the whole body at its finish. Held or
  # streamed, it is the same filter, fed the same pieces.
  @doc "Why a step must hold its body; nil when it streams."
  @spec stream_hold(map()) :: String.t() | nil
  def stream_hold(%{each: []}), do: nil
  def stream_hold(%{each: nil}), do: "the root object is mapped whole"
  def stream_hold(_opts), do: "each names an array inside the body"

  # The body it maps is its side's own, read and written through its filter
  # rather than its inputs: the signature says so, which puts the step in
  # that side's body phase and the body among the parts it writes.
  @impl AlterneraProxy.Plugin
  def signature(_settings, derived) do
    side = Location.phase_side(derived.direction || :request)
    own = %{location: %{in: Location.own_body(side), path: nil}, at: []}
    %{derived | reads: derived.reads ++ [own], writes: derived.writes ++ [own]}
  end

  @impl true
  def call(_inputs, opts, context),
    do: {:stream, [], {Filter, Filter.new(opts, Map.get(context, :body_held?, false))}, []}

  @impl true
  def editor, do: Editor

  @impl true
  def describe(settings), do: Settings.describe(settings)

  @impl true
  def settings_schema do
    [
      %{
        key: "direction",
        type: :enum,
        required: true,
        values: Settings.directions(),
        description: "The body the step maps, and so the one phase it runs in."
      },
      %{
        key: "each",
        type: :string,
        required: false,
        description:
          "A path to an array: the fields map each of its elements. Absent, they map the root object; `$` (or blank) makes the root itself the array."
      },
      %{
        key: "output",
        type: :enum,
        required: false,
        values: Settings.outputs(),
        description:
          "With `each`: `array` (the default) makes the body the array of mapped elements, `in_place` replaces the array where it stands and keeps the rest of the document."
      },
      %{
        key: "missing",
        type: :enum,
        required: false,
        values: Settings.missing_modes(),
        description:
          "A missing or null source: `null` (the default) writes the key with null, `omit` leaves the key out."
      },
      %{
        key: "fields",
        type: :list,
        required: false,
        description:
          "The output keys, in order. Each has exactly one of `from` and `value`; no two have the same `to`. The body must be JSON, within `body_inspect_max_bytes`, while the tenant has `body_transformations_enabled` on.",
        item: %{fields: field_schema()}
      }
    ]
  end

  defp field_schema do
    [
      %{
        key: "to",
        type: :string,
        required: true,
        description: "The output key; a dot path (`price.list`) builds nested objects."
      },
      %{
        key: "from",
        type: :string,
        required: false,
        description:
          "A dot path under the element (or the root without `each`); a number indexes an array."
      },
      %{
        key: "value",
        type: :string,
        required: false,
        description:
          "A constant, read as JSON (`42`, `\"erp\"`); text that is not JSON is a string."
      },
      %{
        key: "default",
        type: :string,
        required: false,
        description: "For a `from` field: a JSON value used when the source is missing or null."
      }
    ]
  end
end
