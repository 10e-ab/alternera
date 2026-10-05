defmodule ReactiveProxy.Plugins.Map do
  @moduledoc """
  Maps the JSON body of the request or of the response to a new shape: a
  declarative list of fields, no code. It covers renaming, projecting and
  restructuring JSON, the work a DataWeave `map` does in Mule.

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
  (`missing: "null"`, the default, as DataWeave does), or leaves the key
  out (`"omit"`). Settings are checked and compiled by
  `Plugins.Map.Settings`; `Plugins.Map.Mapper` runs them.

  JSON only, and the output has the input's format: a body phase cannot
  change `Content-Type`. The body is the decoded one the codec holds within
  the tenant's `body_inspect_max_bytes`, like the Transform plugin's.
  """

  use ReactiveProxy.Plugin,
    id: "map",
    name: "Map",
    description:
      "Maps a JSON body to a new shape with a list of fields: renames, projects and restructures without code.",
    feature: nil

  alias ReactiveProxy.Plugins.Map.Mapper
  alias ReactiveProxy.Plugins.Map.Settings

  @impl true
  def init(settings), do: Settings.init(settings)

  @impl true
  def requirements(%{direction: :request}), do: [:request_body]
  def requirements(%{direction: :response}), do: [:response_body]

  @impl true
  def request_body(body, opts, _context), do: Mapper.run(body, opts)

  @impl true
  def response_body(body, opts, _context), do: Mapper.run(body, opts)

  @impl true
  def editor, do: ReactiveProxyWeb.PipelinesLive.Plugins.MapEditor

  @impl true
  def describe(settings), do: Settings.describe(settings)
end
