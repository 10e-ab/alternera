defmodule AlterneraWeb.ImportResourcesTest do
  @moduledoc """
  The import page with an archive that carries resource-package records
  (spec 069, format version 18): a Resources tick on the Include row, which
  follows the pipelines' role (a record's write needs the tenant admin
  role), a table of each resource's counts, a file this build cannot take
  shown refused, and Results counting what Apply wrote.
  """

  # async: false — the resources' lookup cache tables are the node's.
  use AlterneraWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.MaskingFixtures
  alias Alternera.Resources.{Records, Registry}
  alias AlterneraWeb.ImportLive.RecordPick

  setup do
    {:ok, tenant: create_tenant()}
  end

  defp currency_doc do
    %{
      "format_version" => 18,
      "resource_type" => "resource_records",
      "resource" => "finance.currency",
      "records" => [
        %{"id" => Ecto.UUID.generate(), "code" => "SEK", "name" => "Krona", "decimals" => 2}
      ]
    }
  end

  # An archive holding `docs` as `resources/` files.
  defp archive(docs) do
    files =
      [{~c"meta.yaml", "format_version: 18\nresource_type: archive\n"}] ++
        Enum.map(docs, fn doc ->
          {String.to_charlist("resources/#{doc["resource"]}.json"), Jason.encode!(doc)}
        end)

    {:ok, {_name, zip}} = :zip.create(~c"export.zip", files, [:memory])
    zip
  end

  defp preview(conn, tenant, role, zip) do
    conn = log_in_user(conn, MaskingFixtures.member(tenant, role))
    {:ok, view, _html} = live(conn, "/import")

    view
    |> file_input("#import-upload-form", :import_file, [
      %{name: "export.zip", content: zip, type: "application/zip"}
    ])
    |> render_upload("export.zip")

    view |> element("#import-upload-form") |> render_submit()
    view
  end

  defp codes(tenant) do
    {:ok, %{records: records}} =
      Records.list(
        Registry.get("finance.currency"),
        %{tenant_id: tenant.id, actor: %{system: true}},
        limit: 200
      )

    Enum.map(records, & &1.code)
  end

  defp row(name), do: "#import-resource-#{RecordPick.dom_id(name)}"

  test "a tenant admin sees each resource's counts, imports them and reads the results",
       %{conn: conn, tenant: tenant} do
    view = preview(conn, tenant, "tenant_admin", archive([currency_doc()]))

    assert has_element?(view, "#import-include-resources[checked]")
    assert has_element?(view, "#import-resources")
    assert has_element?(view, "#{row("finance.currency")} td[data-count='create']", "1")
    assert has_element?(view, "#{row("finance.currency")} td[data-count='update']", "0")
    assert has_element?(view, "#{row("finance.currency")} td[data-count='skip']", "0")

    view |> element("button[phx-click='apply_import']") |> render_click()

    results = "#import-results-resource-#{RecordPick.dom_id("finance.currency")}"
    assert has_element?(view, results, "Created: 1")
    assert has_element?(view, results, "Failed: 0")
    assert codes(tenant) == ["SEK"]
  end

  test "unticking Resources hides them and imports none", %{conn: conn, tenant: tenant} do
    view = preview(conn, tenant, "tenant_admin", archive([currency_doc()]))

    view |> element("#import-include-resources") |> render_click()

    refute has_element?(view, "#import-include-resources[checked]")
    refute has_element?(view, "#import-resources")

    view |> element("button[phx-click='apply_import']") |> render_click()

    refute has_element?(view, "[id^='import-results-resource-']")
    assert codes(tenant) == []
  end

  test "a developer gets Resources unticked and disabled", %{conn: conn, tenant: tenant} do
    view = preview(conn, tenant, "developer", archive([currency_doc()]))

    assert has_element?(view, "#import-include-resources[disabled]")
    refute has_element?(view, "#import-include-resources[checked]")
    assert has_element?(view, "#import-resources-read-only-note")

    view |> element("button[phx-click='apply_import']") |> render_click()
    assert codes(tenant) == []
  end

  # A developer imports pipelines; a resource record stays the tenant
  # admin's, so the tick is refused apart from the pipelines'.
  test "a developer is refused when ticking Resources by hand", %{conn: conn, tenant: tenant} do
    view = preview(conn, tenant, "developer", archive([currency_doc()]))

    html = render_click(view, "toggle_include", %{"group" => "resources"})

    assert html =~ "You don&#39;t have permission to import resource records"
    refute has_element?(view, "#import-include-resources[checked]")
    assert codes(tenant) == []
  end

  test "a tenant admin demoted to developer is refused at Apply, and no record is written",
       %{conn: conn, tenant: tenant} do
    user = MaskingFixtures.member(tenant, "tenant_admin")
    {:ok, view, _html} = live(log_in_user(conn, user), "/import")

    view
    |> file_input("#import-upload-form", :import_file, [
      %{name: "import.zip", content: archive([currency_doc()]), type: "application/zip"}
    ])
    |> render_upload("import.zip")

    view |> element("#import-upload-form") |> render_submit()
    assert has_element?(view, "#import-include-resources[checked]")

    MaskingFixtures.set_role_unannounced(user, tenant, "developer")

    html = view |> element("button[phx-click='apply_import']") |> render_click()

    assert html =~ "You don&#39;t have permission to import resource records"
    assert has_element?(view, "#import-include-resources[disabled]")
    assert codes(tenant) == []
  end

  test "a file of a package this build lacks is shown refused, its records skipped",
       %{conn: conn, tenant: tenant} do
    other = %{currency_doc() | "resource" => "nopackage.thing"}
    view = preview(conn, tenant, "tenant_admin", archive([currency_doc(), other]))

    assert has_element?(view, row("nopackage.thing"), "refused")
    assert has_element?(view, row("nopackage.thing"), "nopackage")
    assert has_element?(view, "#{row("nopackage.thing")} td[data-count='skip']", "1")
    refute has_element?(view, row("finance.currency"), "refused")

    view |> element("button[phx-click='apply_import']") |> render_click()

    results = "#import-results-resource-#{RecordPick.dom_id("nopackage.thing")}"
    assert has_element?(view, results, "Skipped: 1")
    assert codes(tenant) == ["SEK"]
  end
end
