defmodule AlterneraProxyWeb.AssistantFilterLinksTest do
  @moduledoc """
  A filtered link the assistant writes (spec 058, R3 follow-up) opens Search
  and the monitor with those filters set: each path is the one
  `AppLinks.agent_link/2` builds, so the pages are tested on the parameters
  exactly as the sidebar would navigate to them.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxyWeb.Assistant.AppLinks

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp path!(href, tenant) do
    {:ok, path} = AppLinks.agent_link(href, tenant.id)
    path
  end

  defp doc(view), do: view |> render() |> Floki.parse_fragment!()

  defp input_value(view, name),
    do:
      doc(view)
      |> Floki.find(~s|input[name="#{name}"]|)
      |> Floki.attribute("value")
      |> List.first()

  # Search names its range select `filters[time_range]`, the monitor's tab
  # `time_range`.
  defp selected_time_range(view, name \\ "filters[time_range]") do
    doc(view)
    |> Floki.find(~s|select[name="#{name}"] option[selected]|)
    |> Floki.attribute("value")
    |> List.first()
  end

  defp checked_methods(view) do
    doc(view)
    |> Floki.find(~s|input[name="filters[methods][]"][checked]|)
    |> Floki.attribute("value")
    |> Enum.sort()
  end

  test "Search opens with the link's url, status, methods and time range", ctx do
    path =
      path!(
        "app:/search?search_type=http&url=/orders&status=4xx|5xx" <>
          "&methods[]=GET&methods[]=POST&time_range=10080",
        ctx.tenant
      )

    {:ok, view, _html} = live(ctx.conn, path)

    assert input_value(view, "filters[url]") == "/orders"
    assert input_value(view, "filters[status]") == "4xx|5xx"
    assert selected_time_range(view) == "10080"
    assert checked_methods(view) == ["GET", "POST"]
  end

  test "the monitor's HTTP tab opens with the link's filters", ctx do
    path =
      path!("app:/monitor?monitor_tab=http&url=localhost&status=500&time_range=1440", ctx.tenant)

    {:ok, view, _html} = live(ctx.conn, path)

    assert input_value(view, "filters[url]") == "localhost"
    assert input_value(view, "filters[status]") == "500"
    assert selected_time_range(view, "time_range") == "1440"
  end
end
