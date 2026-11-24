defmodule AlterneraProxyWeb.WorkbenchApiDefinitionReleasesTest do
  @moduledoc """
  The Releases sub-tab of an API definition's Workbench tab
  (`Workbench.ApiDefinitionItem`): the list of releases with who made each,
  whether a release now would differ from the newest (its revision or its
  schemas and dependencies), the Release
  form (prefilled with the next minor, Patch / Minor / Major, a preview of
  what a release would hold), a refusal shown above it, the form held while
  the tab has unsaved changes, a release made elsewhere read again, and a
  reader seeing the list without the form; Make active on a release, with
  its Active and Live badges without release control (under it:
  `WorkbenchApiDefinitionMakeActiveTest`).
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.LogLevelHelpers, only: [raise_module_level: 2]

  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.ApiDefinitions.Versions
  alias AlterneraProxy.Pipelines.Schema
  alias AlterneraProxyWeb.Workbench.ApiDefinitionItem
  alias AlterneraProxyWeb.WorkbenchLive

  setup %{conn: conn} do
    set_feature_flag(:workbench_enabled, true)
    raise_module_level(WorkbenchLive, :info)
    raise_module_level(ApiDefinitionItem, :error)

    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})

    {:ok, definition} =
      ApiDefinition.create(
        %{
          tenant_id: tenant.id,
          name: "Shop",
          namespace: "shop",
          hosts: ["shop.example.com"],
          document: %{
            "openapi" => "3.1.0",
            "info" => %{"title" => "Shop", "version" => "1"},
            "paths" => %{
              "/orders" => %{"get" => %{"responses" => %{"200" => %{"description" => "ok"}}}}
            }
          }
        },
        actor: user,
        tenant: tenant.id
      )

    {:ok, conn: log_in_user(conn, user), tenant: tenant, user: user, definition: definition}
  end

  defp mount_workbench(conn, key) do
    {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
    render_hook(view, "init", %{"url" => "http://localhost/pipelines", "stored" => nil})
    render_hook(view, "open", %{"item" => key})
    view
  end

  defp open_releases(ctx, conn \\ nil) do
    view =
      mount_workbench(
        conn || ctx.conn,
        ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id)
      )

    view |> element("#p0-api-definition-tabs button[phx-value-tab=releases]") |> render_click()
    view
  end

  defp submit_release(view, version, notes \\ "") do
    view
    |> element("#p0-api-definition-release-form")
    |> render_submit(%{"release" => %{"version" => version, "notes" => notes}})
  end

  defp version_value(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#p0-api-definition-release-version")
    |> LazyHTML.attribute("value")
  end

  test "releases the stored definition and lists it with who made it", ctx do
    view = open_releases(ctx)

    assert has_element?(view, "#p0-api-definition-release-status", "Not released yet.")
    assert has_element?(view, "#p0-api-definition-releases-empty")
    assert version_value(view) == ["1.0.0"]

    assert has_element?(
             view,
             "#p0-api-definition-release-preview",
             "hold 0 schemas and take no dependencies"
           )

    view |> element("#p0-api-definition-release-bump-patch") |> render_click()
    assert version_value(view) == ["0.0.1"]
    view |> element("#p0-api-definition-release-bump-major") |> render_click()
    assert version_value(view) == ["1.0.0"]

    submit_release(view, "1.0.0", "First cut")

    assert {:ok, [release]} =
             Versions.list_for_definition(ctx.tenant.id, ctx.definition.id, ctx.user)

    assert release.version == "1.0.0"
    assert release.notes == "First cut"

    assert has_element?(view, "#p0-api-definition-release-#{release.id}", "First cut")
    assert has_element?(view, "#p0-api-definition-release-#{release.id}", "revision 1")

    assert has_element?(
             view,
             "#p0-api-definition-release-by-#{release.id}",
             to_string(ctx.user.email)
           )

    assert has_element?(view, "#p0-api-definition-release-deps-#{release.id}", "none")
    assert has_element?(view, "#p0-api-definition-release-schemas-#{release.id}", "0")

    assert has_element?(
             view,
             "#p0-api-definition-release-status",
             "Revision 1 is released as 1.0.0."
           )

    assert version_value(view) == ["1.1.0"]
    view |> element("#p0-api-definition-release-bump-minor") |> render_click()
    assert version_value(view) == ["1.1.0"]
  end

  test "a refused release shows its message above the form", ctx do
    {:ok, _release} =
      Versions.release(ctx.tenant.id, ctx.definition.id, "1.0.0", actor: ctx.user)

    view = open_releases(ctx)
    submit_release(view, "1.0.0")

    assert has_element?(view, "#p0-api-definition-release-error", "released already")

    submit_release(view, "one")
    assert has_element?(view, "#p0-api-definition-release-error")

    assert {:ok, [_one]} =
             Versions.list_for_definition(ctx.tenant.id, ctx.definition.id, ctx.user)
  end

  test "the preview names the dependency a release would take", ctx do
    {:ok, _money} =
      Schema.create(
        %{tenant_id: ctx.tenant.id, name: "common/Money", body: %{"type" => "object"}},
        actor: ctx.user,
        tenant: ctx.tenant.id
      )

    {:ok, definitions} =
      ApiDefinition.list_for_tenant(ctx.tenant.id, actor: ctx.user, tenant: ctx.tenant.id)

    common = Enum.find(definitions, &(&1.namespace == "common"))
    {:ok, _release} = Versions.release(ctx.tenant.id, common.id, "2.1.0", actor: ctx.user)

    paths = %{
      "/prices" => %{
        "get" => %{
          "responses" => %{
            "200" => %{
              "description" => "ok",
              "content" => %{
                "application/json" => %{"schema" => %{"$ref" => "registry:common/Money"}}
              }
            }
          }
        }
      }
    }

    document =
      ctx.definition.document
      |> Map.put("x-alternera-dependencies", %{"common" => "^2.0.0"})
      |> Map.put("paths", paths)

    ApiDefinition.update!(ctx.definition, %{document: document},
      actor: ctx.user,
      tenant: ctx.tenant.id
    )

    view = open_releases(ctx)

    assert has_element?(
             view,
             "#p0-api-definition-release-preview",
             "take common 2.1.0 and hold 1 schema"
           )

    submit_release(view, "1.0.0")

    assert {:ok, [release]} =
             Versions.list_for_definition(ctx.tenant.id, ctx.definition.id, ctx.user)

    assert has_element?(view, "#p0-api-definition-release-deps-#{release.id}", "common 2.1.0")
    assert has_element?(view, "#p0-api-definition-release-schemas-#{release.id}", "1")
  end

  test "Release stays closed while a release would be refused, and opens once it would not",
       ctx do
    {:ok, _money} =
      Schema.create(
        %{tenant_id: ctx.tenant.id, name: "common/Money", body: %{"type" => "object"}},
        actor: ctx.user,
        tenant: ctx.tenant.id
      )

    paths = %{
      "/prices" => %{
        "get" => %{
          "responses" => %{
            "200" => %{
              "description" => "ok",
              "content" => %{
                "application/json" => %{"schema" => %{"$ref" => "registry:common/Money"}}
              }
            }
          }
        }
      }
    }

    document =
      ctx.definition.document
      |> Map.put("x-alternera-dependencies", %{"common" => "^2.0.0"})
      |> Map.put("paths", paths)

    ApiDefinition.update!(ctx.definition, %{document: document},
      actor: ctx.user,
      tenant: ctx.tenant.id
    )

    view = open_releases(ctx)

    assert has_element?(view, "#p0-api-definition-release-preview-error", "common")
    assert has_element?(view, "#p0-api-definition-release-submit[disabled]")

    # The library released elsewhere: the preview is read again.
    {:ok, definitions} =
      ApiDefinition.list_for_tenant(ctx.tenant.id, actor: ctx.user, tenant: ctx.tenant.id)

    common = Enum.find(definitions, &(&1.namespace == "common"))
    {:ok, _release} = Versions.release(ctx.tenant.id, common.id, "2.1.0", actor: ctx.user)

    assert has_element?(view, "#p0-api-definition-release-preview", "take common 2.1.0")
    refute has_element?(view, "#p0-api-definition-release-submit[disabled]")
  end

  test "the form waits for unsaved changes to be saved", ctx do
    view = mount_workbench(ctx.conn, ApiDefinitionItem.key(ctx.tenant.id, ctx.definition.id))
    view |> element("#p0-api-definition-tabs button[phx-value-tab=document]") |> render_click()

    view
    |> form("#p0-api-definition-document-form", %{"document" => "openapi: 3.1.0\npaths: {}\n"})
    |> render_change()

    view |> element("#p0-api-definition-tabs button[phx-value-tab=releases]") |> render_click()

    assert has_element?(view, "#p0-api-definition-release-unsaved", "Save or discard")
    assert has_element?(view, "#p0-api-definition-release-form fieldset[disabled]")
    assert has_element?(view, "#p0-api-definition-release-submit[disabled]")

    submit_release(view, "1.0.0")
    assert has_element?(view, "#p0-api-definition-release-error", "Save or discard")

    assert {:ok, []} = Versions.list_for_definition(ctx.tenant.id, ctx.definition.id, ctx.user)
  end

  test "says the stored revision has changes since the newest release", ctx do
    {:ok, _release} =
      Versions.release(ctx.tenant.id, ctx.definition.id, "1.0.0", actor: ctx.user)

    document = put_in(ctx.definition.document, ["info", "version"], "2")

    assert ApiDefinition.update!(ctx.definition, %{document: document},
             actor: ctx.user,
             tenant: ctx.tenant.id
           ).revision == 2

    view = open_releases(ctx)

    assert has_element?(
             view,
             "#p0-api-definition-release-status",
             "has changes since 1.0.0, made from revision 1: document changed (revision 1 → 2)."
           )
  end

  test "a change saved back as it was is no change, though the revision moved", ctx do
    {:ok, _release} =
      Versions.release(ctx.tenant.id, ctx.definition.id, "1.0.0", actor: ctx.user)

    changed = put_in(ctx.definition.document, ["info", "version"], "2")

    changed =
      ApiDefinition.update!(ctx.definition, %{document: changed},
        actor: ctx.user,
        tenant: ctx.tenant.id
      )

    assert ApiDefinition.update!(changed, %{document: ctx.definition.document},
             actor: ctx.user,
             tenant: ctx.tenant.id
           ).revision == 3

    view = open_releases(ctx)

    assert has_element?(
             view,
             "#p0-api-definition-release-status",
             "Revision 3 holds what 1.0.0 holds, made from revision 1."
           )
  end

  test "says a release now would differ when a schema of the namespace changed", ctx do
    {:ok, rates} =
      Schema.create(
        %{tenant_id: ctx.tenant.id, name: "shop/Rates", body: %{"type" => "object"}},
        actor: ctx.user,
        tenant: ctx.tenant.id
      )

    {:ok, _release} =
      Versions.release(ctx.tenant.id, ctx.definition.id, "1.0.0", actor: ctx.user)

    view = open_releases(ctx)
    assert has_element?(view, "#p0-api-definition-release-status", "is released as 1.0.0.")

    {:ok, _saved} =
      Schema.update(rates, %{body: %{"type" => "object", "required" => ["zip"]}},
        actor: ctx.user,
        tenant: ctx.tenant.id
      )

    # Read again on the schema's write, with no reopening.
    assert has_element?(
             view,
             "#p0-api-definition-release-status",
             "Revision 1 is released as 1.0.0, but a release now would differ: " <>
               "schema shop/Rates changed (revision 1 → 2)."
           )
  end

  test "a release made elsewhere is read again", ctx do
    view = open_releases(ctx)
    assert has_element?(view, "#p0-api-definition-releases-empty")

    {:ok, release} =
      Versions.release(ctx.tenant.id, ctx.definition.id, "1.0.0", actor: ctx.user)

    assert has_element?(view, "#p0-api-definition-release-#{release.id}")
    assert version_value(view) == ["1.1.0"]
  end

  test "a reader sees the releases without the form", ctx do
    {:ok, release} =
      Versions.release(ctx.tenant.id, ctx.definition.id, "1.0.0", actor: ctx.user)

    reader = create_user()
    create_membership(reader, ctx.tenant, "log_viewer")

    view = open_releases(ctx, log_in_user(build_conn(), reader))

    assert has_element?(view, "#p0-api-definition-release-#{release.id}")
    refute has_element?(view, "#p0-api-definition-release-form")
  end

  describe "Make active" do
    setup ctx do
      {:ok, first} = Versions.release(ctx.tenant.id, ctx.definition.id, "1.0.0", actor: ctx.user)
      {:ok, second} = Versions.release(ctx.tenant.id, ctx.definition.id, "1.1.0", actor: ctx.user)
      {:ok, first: first, second: second}
    end

    test "makes a release the Active version; without release control it is live at once",
         ctx do
      view = open_releases(ctx)

      assert has_element?(view, "#p0-api-definition-active-status", "No Active version yet")
      assert has_element?(view, "#p0-api-definition-make-active-#{ctx.first.id}")
      assert has_element?(view, "#p0-api-definition-make-active-#{ctx.second.id}")

      assert has_element?(
               view,
               "#p0-api-definition-make-active-#{ctx.first.id}[data-confirm*='Live traffic checks against it at once.']"
             )

      view |> element("#p0-api-definition-make-active-#{ctx.first.id}") |> render_click()

      assert {:ok, %{active_version: "1.0.0"}} =
               Ash.get(ApiDefinition, ctx.definition.id,
                 actor: ctx.user,
                 tenant: ctx.tenant.id
               )

      refute has_element?(view, "#p0-api-definition-make-active-#{ctx.first.id}")
      assert has_element?(view, "#p0-api-definition-make-active-#{ctx.second.id}")
      assert has_element?(view, "#p0-api-definition-release-active-#{ctx.first.id}", "Active")
      assert has_element?(view, "#p0-api-definition-release-live-#{ctx.first.id}", "Live")
      refute has_element?(view, "#p0-api-definition-release-active-#{ctx.second.id}")
      assert has_element?(view, "#p0-api-definition-active-status", "Active version 1.0.0")
    end

    test "waits for unsaved changes", ctx do
      view = open_releases(ctx)
      view |> element("#p0-api-definition-tabs button[phx-value-tab=document]") |> render_click()

      view
      |> form("#p0-api-definition-document-form", %{"document" => "openapi: 3.1.0\npaths: {}\n"})
      |> render_change()

      view |> element("#p0-api-definition-tabs button[phx-value-tab=releases]") |> render_click()

      assert has_element?(view, "#p0-api-definition-make-active-#{ctx.first.id}[disabled]")
    end

    test "a reader sees the badges without Make active", ctx do
      {:ok, _definition} =
        ApiDefinition.make_active(ctx.definition, "1.0.0", actor: ctx.user, tenant: ctx.tenant.id)

      reader = create_user()
      create_membership(reader, ctx.tenant, "log_viewer")

      view = open_releases(ctx, log_in_user(build_conn(), reader))

      assert has_element?(view, "#p0-api-definition-release-active-#{ctx.first.id}")
      refute has_element?(view, "#p0-api-definition-make-active-#{ctx.second.id}")
    end
  end
end
