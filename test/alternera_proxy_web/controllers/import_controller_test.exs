defmodule AlterneraProxyWeb.ImportControllerTest do
  @moduledoc """
  The API apply endpoint's include toggles: which parts of an archive land.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.ExportImport.Archive
  alias AlterneraProxy.Testing.Test, as: TestResource

  setup %{conn: conn} do
    # The archive comes from a source tenant whose recording mode differs
    # from the target's default, so a settings import is visible on the row.
    source = create_tenant(%{name: "Source #{System.unique_integer([:positive])}"})

    {:ok, source} =
      Ash.update(source, %{recording_mode: :record_selected, recorded_hosts: ["api.example.com"]},
        action: :update_recording,
        authorize?: false
      )

    target = create_tenant()
    user = create_user(%{})
    create_membership(user, target, "tenant_admin")
    # tenant_admin: importing settings updates the Tenant resource, whose
    # :update policy now bars an API key below tenant_admin
    # (AlterneraProxy.Checks.ApiKeyInsufficientRole) — this test exercises
    # the settings-import path, so the key must actually qualify for it.
    key = create_api_key(user, target, %{role: :tenant_admin})

    conn =
      conn
      |> put_req_header("authorization", "Bearer #{key.__metadata__[:plaintext_api_key]}")
      |> put_req_header("accept", "application/json")

    {:ok, test} =
      TestResource
      |> Ash.Changeset.for_create(
        :create,
        %{tenant_id: source.id, name: "Archived Test", type: :mock, status_code: 200},
        tenant: source.id,
        authorize?: false
      )
      |> Ash.create(tenant: source.id)

    {:ok, full_zip} = Archive.create_archive([test], [], source)
    {:ok, tests_only_zip} = Archive.create_archive([test], [], source, include_settings: false)

    %{conn: conn, target: target, full_zip: full_zip, tests_only_zip: tests_only_zip}
  end

  defp apply_archive(conn, target, zip, extra \\ %{}) do
    params = Map.merge(%{"data" => zip, "import_mode" => "create_only"}, extra)
    post(conn, "/api/tenants/#{target.id}/import/apply", params)
  end

  defp recording_mode(target),
    do: Ash.get!(Tenant, target.id, authorize?: false).recording_mode

  test "applies everything the archive contains by default", %{
    conn: conn,
    target: target,
    full_zip: zip
  } do
    conn = apply_archive(conn, target, zip)

    assert %{"data" => %{"results" => results}} = json_response(conn, 200)
    assert results["tests"]["created"] == 1
    # Settings are counted per group applied (recording, protocol, ...)
    assert results["settings"]["updated"] >= 1
    assert results["settings"]["failed"] == 0
    assert recording_mode(target) == :record_selected
  end

  test "include_settings=false leaves the tenant settings alone", %{
    conn: conn,
    target: target,
    full_zip: zip
  } do
    conn = apply_archive(conn, target, zip, %{"include_settings" => "false"})

    assert %{"data" => %{"results" => results}} = json_response(conn, 200)
    assert results["tests"]["created"] == 1
    assert results["settings"]["updated"] == 0
    assert recording_mode(target) == :record_all
  end

  test "include_tests=false applies only the rest", %{conn: conn, target: target, full_zip: zip} do
    conn = apply_archive(conn, target, zip, %{"include_tests" => false})

    assert %{"data" => %{"results" => results}} = json_response(conn, 200)
    assert results["tests"]["created"] == 0
    # Settings are counted per group applied (recording, protocol, ...)
    assert results["settings"]["updated"] >= 1
    assert results["settings"]["failed"] == 0
    assert TestResource |> Ash.read!(authorize?: false, tenant: target.id) == []
  end

  test "a tests-only archive changes no setting even with the defaults", %{
    conn: conn,
    target: target,
    tests_only_zip: zip
  } do
    conn = apply_archive(conn, target, zip)

    assert %{"data" => %{"results" => results}} = json_response(conn, 200)
    assert results["tests"]["created"] == 1
    assert results["settings"]["updated"] == 0
    assert recording_mode(target) == :record_all
  end

  test "an include toggle that is not a boolean is a 400", %{
    conn: conn,
    target: target,
    full_zip: zip
  } do
    conn = apply_archive(conn, target, zip, %{"include_settings" => "maybe"})

    assert %{"error" => error} = json_response(conn, 400)
    assert error =~ "include_settings"
    assert recording_mode(target) == :record_all
  end
end
