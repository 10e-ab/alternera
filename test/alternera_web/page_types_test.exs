defmodule AlterneraWeb.PageTypesTest do
  @moduledoc """
  Every signed-in page is one of five types, which `Layouts.app` draws from
  its `page` attribute. The table is the decision per page; a new route
  fails here until it has one.
  """

  use ExUnit.Case, async: true

  alias AlterneraWeb, as: Web

  @types %{
    list: [
      Web.AlertRulesLive,
      Web.AlertsLive,
      Web.DatabaseOutageLive,
      Web.HomeLive,
      Web.MigrationsLive,
      Web.ObservatoryLive,
      Web.PeopleLive,
      Web.PipelinesLive.Index,
      Web.ProxyMonitorLive,
      Web.QuantumReadinessLive,
      Web.SearchLive,
      Web.SolvedBeforeLive,
      Web.SpecsLive,
      Web.SystemsLive,
      Web.TestsLive,
      Web.TurnedOffLive,
      Web.WorkLive
    ],
    record: [
      Web.AlertsLive.Show,
      Web.DocumentLive,
      Web.MigrationsLive.Show,
      Web.ObservatoryLive.Compare,
      Web.ObservatoryLive.Show,
      Web.PeopleLive.Show,
      Web.PipelinesLive.ApiDocsLive,
      Web.RequestLive.New,
      Web.RequestLive.Show,
      Web.SolvedBeforeLive.Entry,
      Web.SpecsLive.Show,
      Web.SystemsLive.Show,
      Web.TenantShowLive,
      Web.UserShowLive
    ],
    settings: [
      Web.AdminLive,
      Web.ExportLive,
      Web.ImportLive,
      Web.RequestLive.Types,
      Web.SettingsLive
    ],
    workspace: [Web.PipelinesLive.Flow, Web.SimulationLive, Web.SimulationRunLive],
    guide: [Web.DocsLive]
  }

  # A resource's own page is a record, the list of them a list. An item's
  # page is a record, or a workspace when the item is edited in it.
  @either [Web.ItemLive, Web.ResourcesLive]

  # Drawn without the frame.
  @frameless [Web.ChangePasswordLive, Web.SetupLive, Web.SignInLive]

  test "every route in the frame has a type, and its page asks for that one" do
    typed = for {type, views} <- @types, view <- views, do: {view, type}
    known = Enum.map(typed, &elem(&1, 0)) ++ @either ++ @frameless

    assert Enum.sort(framed_views()) == Enum.sort(known)

    for {view, type} <- typed do
      assert asked(view) == ["page={:#{type}}"], "#{inspect(view)} is not a #{type} page"
    end

    for view <- @either, do: assert([_] = asked(view))
    for view <- @frameless, do: assert(asked(view) == [])
  end

  defp framed_views do
    for %{metadata: %{phoenix_live_view: {view, _action, _opts, _session}}, path: path} <-
          Phoenix.Router.routes(Web.Router),
        String.starts_with?(inspect(view), "AlterneraWeb."),
        not String.starts_with?(path, ["/guest", "/welcome", "/sign-in"]),
        uniq: true,
        do: view
  end

  # `search_frame` is `Layouts.app` on the page (`Search.TabComponents`).
  defp asked(view) do
    source = view.module_info(:compile)[:source] |> to_string()

    [source, String.replace_suffix(source, ".ex", ".html.heex")]
    |> Enum.filter(&File.exists?/1)
    |> Enum.map_join("\n", &File.read!/1)
    |> then(
      &Regex.scan(~r/<(?:Layouts\.app|\.search_frame)\s+(page=\{.*\})/, &1,
        capture: :all_but_first
      )
    )
    |> List.flatten()
  end
end
