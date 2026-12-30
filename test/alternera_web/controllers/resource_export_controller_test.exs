defmodule AlterneraWeb.ResourceExportControllerTest do
  @moduledoc "**Export CSV** on the Resources page (spec 069, T035)."

  use AlterneraWeb.ConnCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Licensing
  alias Alternera.Resources.Records
  alias Alternera.Resources.Registry

  @path "/resources/finance.currency/export.csv"

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    ctx = %{tenant_id: tenant.id, actor: admin}

    {:ok, _} =
      Records.create(Registry.get("finance.currency"), ctx, %{code: "SEK", name: "Krona"})

    %{conn: log_in_user(conn, admin), tenant: tenant}
  end

  test "downloads the tenant's records with a header row", %{conn: conn} do
    conn = get(conn, @path)

    assert conn.status == 200
    assert [content_type] = get_resp_header(conn, "content-type")
    assert content_type =~ "text/csv"

    assert get_resp_header(conn, "content-disposition") == [
             ~s(attachment; filename="finance.currency.csv")
           ]

    [header, row] = String.split(conn.resp_body, ["\r\n", "\n"], trim: true)
    assert header == "id,code,name,decimals"
    assert row =~ ",SEK,Krona,2"
  end

  test "a member of another tenant is refused that tenant's records", %{tenant: tenant} do
    other = create_tenant()
    stranger = create_user(%{current_tenant_id: other.id})

    conn = build_conn() |> log_in_user(stranger) |> get(@path <> "?tenant_id=#{tenant.id}")
    assert conn.status == 403

    # Their own tenant has none.
    conn = build_conn() |> log_in_user(stranger) |> get(@path)
    assert conn.status == 200
    refute conn.resp_body =~ "SEK"
  end

  test "a log viewer of the tenant is refused", %{tenant: tenant} do
    viewer = Alternera.MaskingFixtures.member(tenant, "log_viewer")
    conn = build_conn() |> log_in_user(viewer) |> get(@path)

    assert conn.status == 403
    refute conn.resp_body =~ "SEK"
  end

  test "is refused without the licence", %{conn: conn} do
    features = Map.new(Licensing.configured_features())
    Licensing.put_test_override(:features, Map.put(features, :resources, false))

    assert conn |> get(@path) |> Map.fetch!(:status) == 403
  end

  test "an unknown resource is not found", %{conn: conn} do
    assert conn |> get("/resources/finance.nope/export.csv") |> Map.fetch!(:status) == 404
  end
end
