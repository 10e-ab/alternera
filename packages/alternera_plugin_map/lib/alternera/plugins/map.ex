defmodule Alternera.Plugins.Map do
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

  use Alternera.Plugin,
    id: "map",
    directional: true,
    streams: true,
    json_doc: true,
    name: "Map",
    description:
      "Maps a JSON body to a new shape with a list of fields: renames, projects and restructures without code.",
    inline: true

  require Logger

  alias Alternera.Plugin.Host
  alias Alternera.Plugin.Inputs
  alias Alternera.Plugin.JsonDoc
  alias Alternera.Plugin.JsonPath
  alias Alternera.Plugin.Location
  alias Alternera.Plugins.Map.Editor
  alias Alternera.Plugins.Map.Filter
  alias Alternera.Plugins.Map.Mapper
  alias Alternera.Plugins.Map.Settings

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

  @max_inline_fields 16

  @doc """
  Whether a step returns in time wherever it runs (`use Alternera.Plugin`'s
  `inline:`): one with at most #{@max_inline_fields} fields, since each is
  read and written for every element of the body.
  """
  @spec inline?(map()) :: boolean()
  def inline?(%{fields: fields}), do: fields <= @max_inline_fields
  def inline?(_opts), do: false

  # `each` over the root array streams (`Alternera.Plugin.BodyFilter`):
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
  @impl Alternera.Plugin
  def signature(_settings, derived) do
    side = Location.phase_side(derived.direction || :request)
    own = %{location: %{in: Location.own_body(side), path: nil}, at: []}
    %{derived | reads: derived.reads ++ [own], writes: derived.writes ++ [own]}
  end

  @doc """
  Whether a step maps through the body's JSON document
  (`use Alternera.Plugin`'s `json_doc:`): one whose `each` names an
  array inside the body. It walks the array an element at a time
  (`JsonDoc.reduce_array/4`), from the body's file for a body held in one,
  never decoding the body whole; `in_place` puts the mapped array where
  the old one stood (`JsonDoc.put_raw/3`, over the file). The root array
  streams instead, and the root object is mapped whole.
  """
  @spec json_doc?(map()) :: boolean()
  def json_doc?(%{each: [_ | _]}), do: true
  def json_doc?(_opts), do: false

  # Through the document where the host gave the step a view to read the
  # body from (the runner always does); a caller that hands the body alone
  # gets the filter.
  @impl true
  def call(inputs, opts, context) do
    if Map.get(context, :phase) in [:request_body, :response_body] and json_doc?(opts) and
         Map.get(context, :view) != nil,
       do: map_doc(inputs, opts, context.phase),
       else: {:stream, [], {Filter, Filter.new(opts, Map.get(context, :body_held?, false))}, []}
  end

  defp map_doc(inputs, opts, phase) do
    own = %{in: phase, path: nil}

    result =
      case opts.output do
        :array ->
          with {:ok, doc} <- Inputs.json_doc(inputs, own),
               {:ok, {mapped, items}} <- held_mapped(inputs, own, doc, opts),
               {:ok, inputs} <- Inputs.with_write(inputs, own, mapped),
               do: {:ok, inputs, %{items: items}}

        :in_place ->
          Inputs.edit_json(inputs, own, fn doc ->
            with {:ok, {mapped, items}} <- held_mapped(inputs, own, doc, opts),
                 {:ok, doc} <- JsonDoc.put_raw(doc, opts.each, mapped) do
              {doc, {:ok, items}}
            else
              other -> {doc, other}
            end
          end)
          |> case do
            {:ok, inputs, {:ok, items}} -> {:ok, inputs, %{items: items}}
            {:ok, _inputs, other} -> other
            other -> other
          end
      end

    answer(result, phase)
  end

  defp answer(result, phase) do
    case result do
      {:ok, _inputs, _summary} = done ->
        done

      {:error, :not_array} ->
        {:skip, :each_not_an_array}

      :error ->
        {:skip, :each_not_an_array}

      {:error, "the body is not JSON"} ->
        {:skip, :not_json}

      {:held, {:claim_refused, kind, message}} ->
        Logger.warning("Map could not claim room to map the body: #{message}")
        {type, extras} = Map.pop!(Host.claim_refusal(kind, phase), :type)
        {:error, type, "the body could not be mapped: #{message}", extras}

      {:held, {:memory_limit, message}} ->
        {:error, "memory_limit", message, %{}}

      {:held, reason} ->
        Logger.error("Map could not map the body: #{reason}")
        {:error, "body_unavailable", "the body could not be mapped: #{reason}", %{}}

      {:error, reason} ->
        Logger.error("Map could not read the body through its document: #{reason}")
        {:skip, reason}
    end
  end

  # The mapped array as text, `{:ok, {binary, count}}`. Over a body the
  # runner handed unread (a file, a document over one) it is built in a
  # process of its own, the array's size claimed and that process under
  # the heap limit for it (`Inputs.held/4`), since the runner accounted
  # for none of it; a body in memory is mapped here.
  defp held_mapped(inputs, own, doc, opts) do
    if is_binary(JsonDoc.body(doc)) do
      mapped(doc, opts)
    else
      with {:ok, {_start, length}} <- JsonDoc.locate(doc, opts.each) do
        case Inputs.held(inputs, own, length, fn -> mapped(doc, opts) end) do
          {:ok, result} -> result
          {:error, reason} -> {:held, reason}
        end
      end
    end
  end

  # The array at `each`, each element decoded, mapped and encoded on its
  # own, as `Mapper.run/2` maps them: `{:ok, {binary, count}}`.
  defp mapped(doc, opts) do
    with {:ok, {out, items}} <-
           JsonDoc.reduce_array(doc, opts.each, {[], 0}, fn bytes, {out, items} ->
             {:ok, json} = JsonPath.decode(bytes)
             separator = if items > 0, do: ",", else: []
             {[out, separator, Mapper.element(json, opts)], items + 1}
           end),
         do: {:ok, {IO.iodata_to_binary(["[", out, "]"]), items}}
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
