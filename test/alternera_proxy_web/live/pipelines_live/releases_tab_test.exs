defmodule AlterneraProxyWeb.PipelinesLive.ReleasesTabTest do
  # async: false — release control is read from SettingsCache by the LiveView
  # process, which only the shared cache reaches.
  use AlterneraProxyWeb.ConnCase, async: false

  import AlterneraProxy.TestHelpers
  import Phoenix.LiveViewTest

  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Releases

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Tab #{System.unique_integer([:positive])}",
          host_pattern: "releases-tab.example.com",
          priority: 100,
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        tenant: tenant.id,
        actor: user
      )
      |> Ash.create!(tenant: tenant.id)

    %{conn: log_in_user(conn, user), tenant: tenant, user: user, pipeline: pipeline}
  end

  defp open(conn) do
    {:ok, view, _html} = live(conn, ~p"/pipelines?pipelines_tab=releases")
    view
  end

  defp newest(ctx) do
    {:ok, [release | _older]} = Releases.list(ctx.tenant.id, ctx.user)
    release
  end

  test "turning control on, saving, creating and activating", ctx do
    view = open(ctx.conn)

    view |> element("#pipelines-releases-control") |> render_click()
    assert has_element?(view, "#pipelines-releases-new-token")
    refute has_element?(view, "#pipelines-releases-row-#{ctx.pipeline.id}")

    ctx.pipeline
    |> Ash.Changeset.for_update(:update, %{priority: 5}, tenant: ctx.tenant.id, actor: ctx.user)
    |> Ash.update!(tenant: ctx.tenant.id)

    view = open(ctx.conn)
    assert has_element?(view, "#pipelines-releases-row-#{ctx.pipeline.id}")

    view
    |> form("#pipelines-releases-form", %{name: "First"})
    |> render_submit(%{"pipeline_ids" => [ctx.pipeline.id]})

    # Ready: the pipeline is still not released.
    assert has_element?(view, "#pipelines-releases-row-#{ctx.pipeline.id}")
    ready = newest(ctx)
    assert ready.activated_at == nil
    assert has_element?(view, "#release-status-#{ready.id}", "Ready")

    view |> element("#release-activate-#{ready.id}") |> render_click()

    assert has_element?(view, "#release-status-#{ready.id}", "Active")
    refute has_element?(view, "#release-delete-#{ready.id}")
    refute has_element?(view, "#pipelines-releases-row-#{ctx.pipeline.id}")
    assert {:ok, []} = Releases.unreleased(ctx.tenant.id, ctx.user)
  end

  test "switches turned elsewhere show at once, and a stale click makes no second release",
       ctx do
    view = open(ctx.conn)
    assert has_element?(view, "#pipelines-releases-control[aria-checked=false]")

    # The API and the MCP tools switch it this way (`ReleaseApi.set_control`).
    tenant = Ash.get!(AlterneraProxy.Accounts.Tenant, ctx.tenant.id, authorize?: false)
    {:ok, tenant} = Releases.turn_on(tenant, ctx.user)
    {:ok, _tenant} = Releases.require_released_apis(tenant, true, ctx.user)

    assert has_element?(view, "#pipelines-releases-control[aria-checked=true]")
    assert has_element?(view, "#pipelines-releases-require-apis[aria-checked=true]")
    assert {:ok, [_turned_on]} = Releases.list(ctx.tenant.id, ctx.user)

    # A click drawn before the change asks for what is already so.
    view |> element("#pipelines-releases-control") |> render_click(%{"on" => "true"})
    assert {:ok, [_turned_on]} = Releases.list(ctx.tenant.id, ctx.user)
    assert has_element?(view, "#pipelines-releases-control[aria-checked=true]")

    view |> element("#pipelines-releases-require-apis") |> render_click()
    assert has_element?(view, "#pipelines-releases-require-apis[aria-checked=false]")
  end

  test "a release activated elsewhere shows as live in an open tab", ctx do
    {:ok, tenant} = Releases.turn_on(ctx.tenant, ctx.user)
    {:ok, ready} = Releases.create(ctx.tenant.id, ctx.user, name: "Later")
    view = open(ctx.conn)
    assert has_element?(view, "#release-status-#{ready.id}", "Ready")

    {:ok, _active} = Releases.activate(tenant, ready.id, ctx.user)

    assert has_element?(view, "#release-status-#{ready.id}", "Active")
    refute has_element?(view, "#release-activate-#{ready.id}")
  end

  test "a ready release is previewed, exported and deleted", ctx do
    {:ok, _tenant} = Releases.turn_on(ctx.tenant, ctx.user)
    {:ok, ready} = Releases.create(ctx.tenant.id, ctx.user, name: "Later")
    view = open(ctx.conn)

    view
    |> form("#pipelines-releases-preview-target", %{"release_id" => ready.id})
    |> render_change()

    assert has_element?(view, "#pipelines-releases-preview-choice option[selected]", "Later")

    view |> element("#release-export-#{ready.id}") |> render_click()
    assert_push_event(view, "download", %{filename: filename, content: content})
    assert filename == "release-#{ready.version}.yaml"
    assert Base.decode64!(content) =~ "pipeline_release"

    view |> element("#release-delete-#{ready.id}") |> render_click()
    refute has_element?(view, "#release-#{ready.id}")
    refute has_element?(view, "#pipelines-releases-preview-choice option", "Later")
  end

  test "the list marks a pipeline saved since the release", ctx do
    {:ok, _tenant} = Releases.turn_on(ctx.tenant, ctx.user)

    {:ok, view, _html} = live(ctx.conn, "/pipelines?pipelines_view=table")
    refute has_element?(view, "#pipeline-not-released-#{ctx.pipeline.id}")

    ctx.pipeline
    |> Ash.Changeset.for_update(:update, %{priority: 5}, tenant: ctx.tenant.id, actor: ctx.user)
    |> Ash.update!(tenant: ctx.tenant.id)

    {:ok, view, _html} = live(ctx.conn, "/pipelines?pipelines_view=table")
    assert has_element?(view, "#pipeline-not-released-#{ctx.pipeline.id}")
  end

  test "a new token is shown once", ctx do
    {:ok, _tenant} = Releases.turn_on(ctx.tenant, ctx.user)
    view = open(ctx.conn)

    view |> element("#pipelines-releases-new-token") |> render_click()
    assert has_element?(view, "#pipelines-releases-token-code")

    refute has_element?(open(ctx.conn), "#pipelines-releases-token-code")
  end

  test "a Call outside the chosen pipelines is named and can be added", ctx do
    caller =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: ctx.tenant.id,
          name: "Caller #{System.unique_integer([:positive])}",
          host_pattern: "releases-tab.example.com",
          priority: 90,
          before: [
            %{
              "id" => "call",
              "plugin" => "call",
              "settings" => %{"pipeline_id" => to_string(ctx.pipeline.id)}
            }
          ],
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        tenant: ctx.tenant.id,
        actor: ctx.user
      )
      |> Ash.create!(tenant: ctx.tenant.id)

    {:ok, _tenant} = Releases.turn_on(ctx.tenant, ctx.user)

    # Saved after control went on, so only the caller is unreleased.
    caller
    |> Ash.Changeset.for_update(:update, %{priority: 91}, tenant: ctx.tenant.id, actor: ctx.user)
    |> Ash.update!(tenant: ctx.tenant.id)

    view = open(ctx.conn)
    assert has_element?(view, "#pipelines-releases-calls-outside", ctx.pipeline.name)
    refute has_element?(view, "#pipelines-releases-row-#{ctx.pipeline.id}")

    view |> element("#pipelines-releases-add-calls") |> render_click()

    refute has_element?(view, "#pipelines-releases-calls-outside")
    assert has_element?(view, "#pipelines-releases-row-#{ctx.pipeline.id}")

    view
    |> form("#pipelines-releases-form")
    |> render_submit(%{"pipeline_ids" => [to_string(caller.id), to_string(ctx.pipeline.id)]})

    assert map_size(newest(ctx).selection) == 2
  end

  test "filtering the proxy users hides rows and keeps who is chosen", ctx do
    AlterneraProxy.Licensing.put_test_override(:features, [:compiled_proxy_users])
    {:ok, tenant} = Releases.turn_on(ctx.tenant, ctx.user)
    wanted = create_proxy_user(tenant, %{display_name: "Wanted"})
    other = create_proxy_user(tenant, %{display_name: "Other"})
    {:ok, _tenant} = Releases.set_preview_proxy_users(tenant, [other.id], ctx.user)

    view = open(ctx.conn)

    view
    |> element("#pipelines-releases-proxy-users")
    |> render_change(%{"_target" => ["proxy_user_filter"], "proxy_user_filter" => "want"})

    assert has_element?(view, "#pipelines-releases-proxy-user-#{wanted.id}.flex")
    assert has_element?(view, "#pipelines-releases-proxy-user-#{other.id}.hidden")

    {:ok, tenant} = Ash.get(AlterneraProxy.Accounts.Tenant, tenant.id, authorize?: false)
    assert tenant.release_preview_proxy_user_ids == [other.id]

    view
    |> element("#pipelines-releases-proxy-users")
    |> render_change(%{"_target" => ["proxy_user_filter"], "proxy_user_filter" => "nobody"})

    assert has_element?(view, "#pipelines-releases-proxy-users-none")
  end

  test "Activate offers the forms while a variable is missing", ctx do
    {:ok, tenant} = Releases.turn_on(ctx.tenant, ctx.user)

    ctx.pipeline
    |> Ash.Changeset.for_update(
      :update,
      %{
        before: [
          %{
            "id" => "set-header",
            "plugin" => "rewrite",
            "settings" => %{
              "rewrites" => [%{"type" => "headers", "set" => %{"X-Region" => "{{REGION}}"}}]
            }
          }
        ]
      },
      tenant: tenant.id,
      actor: ctx.user
    )
    |> Ash.update!(tenant: tenant.id)

    {:ok, ready} = Releases.create(tenant.id, ctx.user, pipeline_ids: [ctx.pipeline.id])
    view = open(ctx.conn)

    assert has_element?(view, "#release-needs-variables-#{ready.id}", "Needs 1 variable")
    refute has_element?(view, "#release-activate-#{ready.id}")

    view |> element("#release-variables-#{ready.id}") |> render_click()
    # Drawn below the list, so it brings itself into view as it opens.
    assert view
           |> element("#release-variables-panel-#{ready.id}")
           |> render() =~ "alternera:scroll-into-view"

    assert has_element?(view, "#release-variables-form-status-REGION", "Missing")
    assert has_element?(view, "#release-variables-activate[disabled]")

    view
    |> form("#release-variables-form", %{"variables" => %{"REGION" => %{"value" => "eu"}}})
    |> render_submit()

    refute has_element?(view, "#release-variables-activate[disabled]")
    view |> element("#release-variables-activate") |> render_click()

    assert has_element?(view, "#release-status-#{ready.id}", "Active")
  end

  defp save_again(ctx, priority) do
    ctx.pipeline
    |> Ash.Changeset.for_update(:update, %{priority: priority},
      tenant: ctx.tenant.id,
      actor: ctx.user
    )
    |> Ash.update!(tenant: ctx.tenant.id)
  end

  test "a release gets the version filled in, chosen or typed, and shows it", ctx do
    {:ok, _tenant} = Releases.turn_on(ctx.tenant, ctx.user)
    {:ok, first} = Releases.create(ctx.tenant.id, ctx.user, version: "1.4.2", name: "First")
    save_again(ctx, 5)
    view = open(ctx.conn)

    assert has_element?(view, "#release-version-#{first.id}", "1.4.2")
    assert has_element?(view, "#pipelines-releases-version[value='1.5.0']")

    view |> element("#pipelines-releases-version-patch") |> render_click()
    assert has_element?(view, "#pipelines-releases-version[value='1.4.3']")
    view |> element("#pipelines-releases-version-major") |> render_click()
    assert has_element?(view, "#pipelines-releases-version[value='2.0.0']")

    view
    |> form("#pipelines-releases-form", %{version: "2.0.0", name: "Second"})
    |> render_submit(%{"pipeline_ids" => [ctx.pipeline.id]})

    second = newest(ctx)
    assert second.version == "2.0.0"
    assert has_element?(view, "#release-version-#{second.id}", "2.0.0")
    assert has_element?(view, "#pipelines-releases-add-to option", "Release 2.0.0: Second")
    # The form suggests the next one again.
    assert has_element?(view, "#pipelines-releases-version[value='2.1.0']")

    view
    |> form("#pipelines-releases-form", %{version: "2.0.0"})
    |> render_submit(%{"pipeline_ids" => [ctx.pipeline.id]})

    assert has_element?(
             view,
             "#pipelines-releases-version-errors",
             "version 2.0.0 is released already"
           )

    assert has_element?(view, "#pipelines-releases-version.alternera-input-error")
    refute has_element?(view, "#pipelines-releases-refusal")
    assert newest(ctx).id == second.id

    view
    |> form("#pipelines-releases-form", %{version: "2"})
    |> render_submit(%{"pipeline_ids" => [ctx.pipeline.id]})

    assert has_element?(view, "#pipelines-releases-version-errors", "is not a version")
    assert has_element?(view, "#pipelines-releases-version[value='2']")
  end

  # A step naming an API definition without a version reads its draft,
  # which a release refuses (`ApiDefinitions.DraftLinks`).
  defp draft_linked_pipeline!(ctx) do
    {:ok, _definition} =
      ApiDefinition.create(
        %{
          tenant_id: ctx.tenant.id,
          name: "Shop",
          namespace: "shop",
          hosts: ["releases-tab.example.com"],
          base_path: "/v1",
          document: %{
            "openapi" => "3.1.0",
            "info" => %{"title" => "Shop", "version" => "1"},
            "paths" => %{}
          }
        },
        actor: ctx.user,
        tenant: ctx.tenant.id
      )

    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: ctx.tenant.id,
        name: "Draft linked",
        host_pattern: "releases-tab.example.com",
        priority: 50,
        before: [
          %{
            "id" => "check",
            "plugin" => "validate_api",
            "settings" => %{"api_definition" => "Shop"}
          }
        ],
        implementation: [%{"id" => "upstream", "type" => "upstream"}]
      },
      tenant: ctx.tenant.id,
      actor: ctx.user
    )
    |> Ash.create!(tenant: ctx.tenant.id)
  end

  test "a draft link refusal is shown in full on create and on add", ctx do
    {:ok, tenant} = Releases.turn_on(ctx.tenant, ctx.user)
    {:ok, _tenant} = Releases.require_released_apis(tenant, true, ctx.user)
    {:ok, ready} = Releases.create(ctx.tenant.id, ctx.user, pipeline_ids: [ctx.pipeline.id])
    draft = draft_linked_pipeline!(ctx)
    view = open(ctx.conn)

    view
    |> form("#pipelines-releases-form")
    |> render_submit(%{"pipeline_ids" => [to_string(draft.id)]})

    assert has_element?(view, "#pipelines-releases-refusal", "The release could not be created")

    assert has_element?(
             view,
             "#pipelines-releases-refusal",
             "give these a version range: Draft linked: step check: api_definition Shop has no version"
           )

    refute has_element?(view, "#pipelines-releases-version-errors")
    assert newest(ctx).id == ready.id

    view |> element("#pipelines-releases-add") |> render_click()

    assert has_element?(
             view,
             "#pipelines-releases-refusal",
             "The pipelines could not be added to the release"
           )

    assert has_element?(view, "#pipelines-releases-refusal", "api_definition Shop has no version")
    assert map_size(newest(ctx).selection) == 1
  end

  test "turning control on with a draft link says which link refused it", ctx do
    {:ok, _tenant} = Releases.require_released_apis(ctx.tenant, true, ctx.user)
    draft_linked_pipeline!(ctx)
    view = open(ctx.conn)

    view |> element("#pipelines-releases-control") |> render_click()

    assert has_element?(
             view,
             "#pipelines-releases-control-refusal",
             "Release control could not be changed"
           )

    assert has_element?(
             view,
             "#pipelines-releases-control-refusal",
             "Draft linked: step check: api_definition Shop has no version"
           )

    refute has_element?(view, "#pipelines-releases-new-token")
  end

  test "draft links are listed before a release, and refused only when required", ctx do
    draft = draft_linked_pipeline!(ctx)
    view = open(ctx.conn)

    view |> element("#pipelines-releases-control") |> render_click()
    refute has_element?(view, "#pipelines-releases-control-refusal")

    {:ok, _draft} =
      draft
      |> Ash.Changeset.for_update(:update, %{priority: 51},
        tenant: ctx.tenant.id,
        actor: ctx.user
      )
      |> Ash.update()

    view = open(ctx.conn)

    assert has_element?(
             view,
             "#pipelines-releases-draft-links",
             "Draft linked: step check: api_definition Shop has no version"
           )

    assert has_element?(
             view,
             "#pipelines-releases-draft-links",
             "pins the definition as stored when it is made"
           )

    assert has_element?(view, "#pipelines-releases-require-apis[aria-checked='false']")

    view |> element("#pipelines-releases-require-apis") |> render_click()

    assert has_element?(view, "#pipelines-releases-require-apis[aria-checked='true']")
    assert has_element?(view, "#pipelines-releases-draft-links", "A release of these is refused")

    view
    |> element("#pipelines-releases-form")
    |> render_change(%{"_target" => ["pipeline_ids"], "pipeline_ids" => []})

    refute has_element?(view, "#pipelines-releases-draft-links")
  end

  test "an outcome shows as a toast, and a refused activation says why", ctx do
    {:ok, tenant} = Releases.turn_on(ctx.tenant, ctx.user)
    draft = draft_linked_pipeline!(ctx)
    {:ok, ready} = Releases.create(ctx.tenant.id, ctx.user, pipeline_ids: [draft.id])
    {:ok, _tenant} = Releases.require_released_apis(tenant, true, ctx.user)
    view = open(ctx.conn)

    view |> element("#release-activate-#{ready.id}") |> render_click()

    # The component's own flash never reaches the page; the toast does.
    assert_push_event(view, "notification", %{type: "error", message: message})
    assert message =~ "The release could not be activated: A release reads released API"
    assert message =~ "Draft linked: step check: api_definition Shop has no version"
    assert has_element?(view, "#release-status-#{ready.id}", "Ready")

    view |> element("#release-delete-#{ready.id}") |> render_click()
    assert_push_event(view, "notification", %{type: "success", message: "Release deleted"})
  end
end
