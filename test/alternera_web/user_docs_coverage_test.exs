defmodule AlterneraWeb.UserDocsCoverageTest do
  @moduledoc """
  Every user-facing surface — LiveView page, tab, tenant settings group —
  has a help link into the user guide, and the registry that says so
  (`UserDocs.Coverage`) is checked against the router, the tab bars and
  `Tenant.settings_field_groups/0`, so a new surface fails here until it is
  documented. Contract: `specs/039-user-guide-full/contracts/help-and-coverage.md`.
  """
  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Accounts.Tenant
  alias AlterneraWeb.TenantShow.SettingsTab
  alias AlterneraWeb.UserDocs.{Coverage, Help}

  @web_root Path.expand("../../lib/alternera_web", __DIR__)

  defp registry(kind), do: Enum.filter(Coverage.surfaces(), &(&1.kind == kind))

  # Surfaces the guide deliberately omits, with the reason, live in
  # `Coverage.undocumented/0` — one list rather than one here and one there.
  defp blacklisted(kind) do
    for {shape, _reason} <- Coverage.undocumented(),
        elem(shape, 0) == kind,
        do: shape
  end

  defp undocumented_pages, do: for({:page, module} <- blacklisted(:page), do: module)
  defp undocumented_tabs, do: for({:tab, bar, id} <- blacklisted(:tab), do: {bar, id})

  defp assert_same(expected, actual, what) do
    expected = MapSet.new(expected)
    actual = MapSet.new(actual)
    missing = MapSet.difference(expected, actual) |> Enum.sort()
    stale = MapSet.difference(actual, expected) |> Enum.sort()

    assert missing == [] and stale == [],
           "#{what}: missing from Coverage #{inspect(missing)}, stale in Coverage #{inspect(stale)}"
  end

  describe "the registry" do
    test "covers every routed LiveView except the excluded ones" do
      # Library LiveViews (AshAdmin, AshAuthentication, Oban.Web, LiveDashboard)
      # are not surfaces of this app's UI.
      expected =
        for route <- AlterneraWeb.Router.__routes__(),
            route.plug == Phoenix.LiveView.Plug,
            module = route.metadata.phoenix_live_view |> elem(0),
            String.starts_with?(Atom.to_string(module), "Elixir.AlterneraWeb."),
            module not in undocumented_pages(),
            uniq: true,
            do: module

      assert_same(expected, Enum.map(registry(:page), & &1.module), "pages")
    end

    test "covers every tab of every tab bar" do
      literal =
        for file <- Path.wildcard(Path.join(@web_root, "live/**/*.{heex,ex}")),
            source = File.read!(file),
            [_, id] <- Regex.scan(~r/<:tab\b[^>]*?\bid="([a-z_]+)"/s, source),
            do: {Path.relative_to(file, Path.expand("../..", @web_root)), id}

      assert_same(
        literal -- undocumented_tabs(),
        Enum.map(registry(:tab), &{&1.tab_bar, &1.tab}),
        "tabs"
      )
    end

    test "the blacklist names real surfaces and gives a reason for each" do
      routed =
        for route <- AlterneraWeb.Router.__routes__(),
            route.plug == Phoenix.LiveView.Plug,
            uniq: true,
            do: route.metadata.phoenix_live_view |> elem(0)

      tabs =
        for file <- Path.wildcard(Path.join(@web_root, "live/**/*.{heex,ex}")),
            source = File.read!(file),
            [_, id] <- Regex.scan(~r/<:tab\b[^>]*?\bid="([a-z_]+)"/s, source),
            do: {Path.relative_to(file, Path.expand("../..", @web_root)), id}

      for {shape, reason} <- Coverage.undocumented() do
        assert is_binary(reason) and reason != "", "#{inspect(shape)} needs a reason"

        case shape do
          {:page, module} ->
            assert module in routed, "#{inspect(module)} is blacklisted but has no route"

          {:tab, bar, id} ->
            assert {bar, id} in tabs, "tab #{id} of #{bar} is blacklisted but does not exist"

          {:settings_group, group} ->
            groups = for {g, _, _} <- Tenant.settings_field_groups(), do: g
            assert group in groups, "settings group #{group} is blacklisted but does not exist"
        end
      end
    end

    test "covers every tenant settings group" do
      expected = for {group, _action, _fields} <- Tenant.settings_field_groups(), do: group

      assert_same(
        expected,
        Enum.map(registry(:settings_group), & &1.group) |> Enum.uniq(),
        "groups"
      )
    end

    test "every surface has a registered help topic and a unique id" do
      ids = Enum.map(Coverage.surfaces(), & &1.id)
      assert ids == Enum.uniq(ids)

      for surface <- Coverage.surfaces(),
          do: assert(surface.topic in Help.topics(), inspect(surface))
    end

    test "every surface's template carries the help link for its topic" do
      for surface <- Coverage.surfaces() do
        path = Path.expand(Path.join("../..", surface.template), __DIR__)
        assert File.exists?(path), "#{surface.id}: #{surface.template} does not exist"

        # The link is written out, or handed to a component that draws it
        # in its card head (`help=` on `RecordPage.card_head/1`,
        # `intro_help=` on the tasks panel, `topic=` on `ListPage.list_header/1`).
        assert File.read!(path) =~
                 ~r/(<\.(?:help_link|list_header)\s[^>]*topic=|\s(?:intro_)?help=)\{:#{surface.topic}\}/,
               "#{surface.id}: #{surface.template} has no <.help_link topic={:#{surface.topic}}"
      end
    end
  end

  describe "rendered" do
    setup %{conn: conn} do
      tenant = create_tenant()

      user =
        create_user(%{
          email: "docs-coverage-#{System.unique_integer([:positive])}@test.com",
          current_tenant_id: tenant.id
        })

      {:ok, conn: log_in_user(conn, user), tenant: tenant}
    end

    test "the monitor carries the filters help link", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)
      assert has_element?(view, "a[data-help-topic=exchange_filters]")
      assert has_element?(view, "a[data-help-topic=monitor]")
    end

    test "the tenant settings pages carry one help link per settings group they edit",
         %{conn: conn, tenant: tenant} do
      shown =
        for page <- SettingsTab.pages(),
            topic <- help_topics_on(conn, "/tenants/#{tenant.id}?tenants_tab=#{page}"),
            into: MapSet.new(),
            do: topic

      on_pages =
        Enum.filter(
          registry(:settings_group),
          &String.ends_with?(&1.template, "settings_tab.html.heex")
        )

      assert length(on_pages) >= 9

      for surface <- on_pages do
        assert to_string(surface.topic) in shown,
               "no help link for settings group #{surface.group} (#{surface.topic})"
      end
    end
  end

  defp help_topics_on(conn, path) do
    {:ok, view, _html} = live(conn, path)

    view
    |> render_async(5_000)
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("a[data-help-topic]")
    |> LazyHTML.attribute("data-help-topic")
  end
end
