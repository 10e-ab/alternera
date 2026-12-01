defmodule AlterneraProxyWeb.ImportControllerTest do
  @moduledoc """
  The API apply endpoint's include toggles: which parts of an archive land.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.ExportImport.Archive
  alias AlterneraProxy.Pipelines.Recipe
  alias AlterneraProxy.Pipelines.Recipes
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

    # A recipe, written past its check: it lands stale on the target (its
    # test never ran), which is enough to see it travel.
    recipe =
      Recipe
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: source.id,
          title: "Archived recipe",
          description: "Travels with Export All.",
          pipeline_text: "name: archived recipe\n",
          tests_text: "- name: a test\n"
        },
        tenant: source.id,
        authorize?: false,
        private_arguments: %{checked: true}
      )
      |> Ash.create!()

    {:ok, recipes_zip} = Archive.create_archive([], [], source, recipes: [recipe])

    %{
      conn: conn,
      target: target,
      full_zip: full_zip,
      tests_only_zip: tests_only_zip,
      recipes_zip: recipes_zip
    }
  end

  defp apply_archive(conn, target, zip, extra \\ %{}) do
    params = Map.merge(%{"data" => zip, "import_mode" => "create_only"}, extra)
    post(conn, "/api/tenants/#{target.id}/import/apply", params)
  end

  defp recording_mode(target),
    do: Ash.get!(Tenant, target.id, authorize?: false).recording_mode

  test "a secret that is not text is refused by name, not dropped", %{
    conn: conn,
    target: target,
    full_zip: zip
  } do
    for secrets <- [%{"TOKEN" => 12}, ~s({"TOKEN": 12})] do
      assert %{"error" => "secrets: the value of TOKEN must be text"} =
               conn |> apply_archive(target, zip, %{"secrets" => secrets}) |> json_response(400)
    end

    assert %{"error" => "secrets must be a JSON object" <> _} =
             conn |> apply_archive(target, zip, %{"secrets" => "[1]"}) |> json_response(400)

    assert conn |> apply_archive(target, zip, %{"secrets" => ""}) |> json_response(200)
  end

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

  test "the preview leaves out the groups the include switches leave out", %{
    conn: conn,
    target: target,
    full_zip: zip
  } do
    preview = fn extra ->
      params = Map.merge(%{"data" => zip, "import_mode" => "create_only"}, extra)

      conn
      |> post("/api/tenants/#{target.id}/import/validate", params)
      |> json_response(200)
      |> Map.fetch!("data")
    end

    all = preview.(%{})
    assert all["summary"]["tests"]["create"] == 1
    assert all["summary"]["settings"]["update"] == 1
    assert Enum.any?(all["changes"], &(&1["resource_type"] == "test"))

    out = preview.(%{"include_tests" => "false", "include_settings" => false})
    assert out["summary"]["tests"]["create"] == 0
    assert out["summary"]["settings"]["update"] == 0
    refute Enum.any?(out["changes"], &(&1["resource_type"] == "test"))

    # The same refusal of a switch that is not a boolean as Apply's.
    assert %{"error" => "Invalid include_tests" <> _} =
             conn
             |> post("/api/tenants/#{target.id}/import/validate", %{
               "data" => zip,
               "include_tests" => "maybe"
             })
             |> json_response(400)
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

  test "an archive's recipes land, and include_recipes=false leaves them out", %{
    conn: conn,
    target: target,
    recipes_zip: zip
  } do
    left_out = apply_archive(conn, target, zip, %{"include_recipes" => "false"})

    assert %{"data" => %{"results" => %{"recipes" => %{"created" => 0}}}} =
             json_response(left_out, 200)

    assert Recipes.list(target.id) == {:ok, []}

    conn = apply_archive(conn, target, zip)

    assert %{"data" => %{"results" => %{"recipes" => recipes}}} = json_response(conn, 200)
    assert recipes["created"] == 1
    assert recipes["failed"] == 0
    assert [stale] = recipes["landed_stale"]
    assert stale =~ "Archived recipe"
    assert {:ok, [%{slug: "archived_recipe", stale: true}]} = Recipes.list(target.id)
  end

  test "include_recipes that is not a boolean is a 400", %{
    conn: conn,
    target: target,
    recipes_zip: zip
  } do
    conn = apply_archive(conn, target, zip, %{"include_recipes" => "maybe"})

    assert %{"error" => error} = json_response(conn, 400)
    assert error =~ "include_recipes"
    assert Recipes.list(target.id) == {:ok, []}
  end
end
