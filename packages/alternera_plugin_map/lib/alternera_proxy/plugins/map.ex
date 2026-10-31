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
    name: "Map",
    description:
      "Maps a JSON body to a new shape with a list of fields: renames, projects and restructures without code.",
    feature: nil

  alias AlterneraProxy.Plugin.JsonArrayStream, as: ArrayStream
  alias AlterneraProxy.Plugin.JsonPath
  alias AlterneraProxy.Plugins.Map.Editor
  alias AlterneraProxy.Plugins.Map.Mapper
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

  @impl true
  def init(settings), do: Settings.init(settings)

  @impl true
  def requirements(%{direction: :request}), do: [:request_body]
  def requirements(%{direction: :response}), do: [:response_body]

  @impl true
  def request_body(body, opts, _context), do: Mapper.run(body, opts)

  @impl true
  def response_body(body, opts, _context), do: Mapper.run(body, opts)

  # `each` over the root array streams (`AlterneraProxy.Plugin`'s "Streaming
  # steps"): `JsonArrayStream` hands over each element's text as it
  # completes, decoded and mapped as the held path maps it, so the body is
  # never held; memory is bounded by the largest element. A body that is not
  # an array is told apart before anything is sent and goes on as it came,
  # as the held path skips it; one that breaks off after elements went out
  # fails the step (`malformed_body`), and the codec cuts it off.
  @impl true
  def streams?(%{each: []}), do: true
  def streams?(%{each: nil}), do: {:holds, "the root object is mapped whole"}
  def streams?(_opts), do: {:holds, "each names an array inside the body"}

  @impl true
  def stream_init(opts, _context),
    do: {:ok, [], %{opts: opts, scan: ArrayStream.new(), mode: :scan, items: 0, opened?: false}}

  @impl true
  def stream_chunk(bytes, %{mode: :pass} = state), do: {:ok, bytes, state}

  def stream_chunk(bytes, %{mode: :scan} = state) do
    case ArrayStream.feed(state.scan, bytes) do
      {:ok, elements, scan} ->
        opening = if not state.opened? and ArrayStream.opened?(scan), do: "[", else: []
        mapped(elements, %{state | scan: scan, opened?: ArrayStream.opened?(scan)}, [opening])

      {:not_array, seen} ->
        {:ok, seen, Map.merge(state, %{mode: :pass, skipped: "each_not_an_array"})}

      {:error, reason} ->
        malformed(reason)
    end
  end

  @impl true
  def stream_finish(%{mode: :pass} = state), do: {:ok, [], %{skipped: state.skipped}}

  def stream_finish(state) do
    case ArrayStream.finish(state.scan) do
      :ok -> {:ok, "]", %{items: state.items}}
      :not_array -> {:ok, ArrayStream.pending(state.scan), %{skipped: "not_json"}}
      {:error, reason} -> malformed(reason)
    end
  end

  # Bytes the step cannot read once elements went out are the body's
  # failure, not the step's (`Pipelines.Runner.stream_body_failure?/1`).
  defp malformed(reason),
    do: {:error, :malformed_body, "the body stopped being a JSON array (#{reason})"}

  defp mapped([], state, out), do: {:ok, out, state}

  defp mapped([text | rest], state, out) do
    case JsonPath.decode(text) do
      {:ok, json} ->
        separator = if state.items > 0, do: ",", else: []

        mapped(rest, %{state | items: state.items + 1}, [
          out,
          separator,
          Mapper.element(json, state.opts)
        ])

      {:error, _reason} ->
        malformed(:element_not_json)
    end
  end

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
