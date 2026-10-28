defmodule AlterneraProxyWeb.Components.AdvancedSearchFieldOrderTest do
  @moduledoc """
  The condition row's field picker lists the catalogue by label. The
  catalogue is a map, and a map of more than 32 keys iterates in hash order,
  so without the sort the picker came out in no order a reader could follow.
  """
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias AlterneraProxy.Search.Fields
  alias AlterneraProxyWeb.Components.AdvancedSearch

  test "the field picker is sorted by label, whatever the catalogue's size" do
    fields = Fields.HttpExchange.supported_fields()
    assert map_size(fields) > 32

    labels =
      render_component(&AdvancedSearch.condition_row/1,
        condition: %{"field" => "url", "operator" => "contains", "value" => ""},
        path: "",
        index: 0,
        fields: fields
      )
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s(select[name="field"] option))
      |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))

    assert length(labels) == map_size(fields)
    assert labels == Enum.sort_by(labels, &String.downcase/1)
  end
end
