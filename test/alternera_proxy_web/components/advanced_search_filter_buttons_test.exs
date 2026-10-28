defmodule AlterneraProxyWeb.Components.AdvancedSearchFilterButtonsTest do
  @moduledoc """
  The include / exclude magnifiers on an expanded row carry the operator the
  condition will use. URL joins the bodies on the contains pair: the button
  holds the query-stripped display URL and `contains` on a URL is the
  path-only match, whereas `equals` compared it against the full stored URL
  and never matched an exchange that had a query string.
  """
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias AlterneraProxyWeb.Components.AdvancedSearch

  defp buttons(field) do
    render_component(&AdvancedSearch.filter_buttons/1,
      field: field,
      value: "http://www.example.com/api",
      key: nil
    )
  end

  test "url uses the path-only contains pair" do
    html = buttons("url")
    assert html =~ ~s(phx-value-operator="contains")
    assert html =~ ~s(phx-value-operator="not_contains")
    refute html =~ ~s(phx-value-operator="eq")
  end

  test "method still uses equality" do
    html = buttons("method")
    assert html =~ ~s(phx-value-operator="eq")
    assert html =~ ~s(phx-value-operator="not_eq")
  end
end
