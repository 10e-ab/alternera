defmodule AlterneraProxyWeb.TenantShow.RecipesSectionTest do
  @moduledoc """
  The Assistant tab's Recipes sub-tab (`TenantShow.RecipesSection`): the
  table says each recipe's status in words and its size, New with Check
  and Save keeps a recipe whose tests pass, a failing check is refused
  with its message, Edit and Delete act on a row, Try a search finds the
  tenant's recipe, History shows its versions, a member who is not a
  tenant admin reads without controls, and the pipelines list's Save as
  recipe lands in the editor filled from the pipeline.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Mcp.PipelinesTools
  alias AlterneraProxy.Mcp.RecipeCheck
  alias AlterneraProxy.Pipelines.Recipe
  alias AlterneraProxy.Pipelines.RecipeIndex
  alias AlterneraProxyWeb.TenantShow.ContextSection
  alias AlterneraProxyWeb.TenantShow.RecipesSection

  @pipeline """
  name: orders trace header
  host_pattern: api.shop.example
  before:
    - id: add-trace
      plugin: set
      configuration:
        values:
          - {to: {in: request_headers, name: X-Trace-Origin}, value: edge}
  implementation:
    - id: upstream
      plugin: upstream
  """

  @tests """
  - name: sends the trace origin upstream
    request: {method: GET, url: http://api.shop.example/orders/1}
    expectations:
      assertions:
        - {type: request_header, header_name: X-Trace-Origin, operator: equals, value: edge}
  """

  @failing_tests String.replace(@tests, "value: edge}", "value: core}")

  @attrs %{
    title: "Add the standard tracing header",
    description:
      "Every request upstream carries X-Trace-Origin: edge, as the platform team asks.",
    category: :headers,
    labels: %{"plugin" => "set", "side" => "before"},
    pipeline_text: @pipeline,
    tests_text: @tests
  }

  @form "#recipe-form"

  defp features(overrides),
    do:
      Licensing.put_test_override(
        :features,
        Map.merge(Map.new(Licensing.configured_features()), overrides)
      )

  setup %{conn: conn} do
    features(%{multi_user: true, multi_tenant: true, assistant: true, version_history: true})
    tenant = create_tenant()
    AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    # Setting the current tenant makes the user its tenant admin.
    owner = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, owner), owner: owner, tenant: tenant}
  end

  defp open(conn, tenant) do
    {:ok, view, _html} =
      live(conn, "/tenants/#{tenant.id}?tenants_tab=assistant_recipes")

    view
  end

  defp recipe!(tenant, owner, attrs \\ %{}) do
    {:ok, recipe} = RecipeCheck.create(Map.merge(@attrs, attrs), tenant.id, owner)
    recipe
  end

  # A row past the check, stale with a reason, as an import that failed it.
  defp stale!(tenant, attrs) do
    Recipe
    |> Ash.Changeset.for_create(
      :create,
      @attrs |> Map.merge(attrs) |> Map.put(:tenant_id, tenant.id),
      tenant: tenant.id,
      authorize?: false,
      private_arguments: %{checked: true, stale_reason: "sends the trace origin upstream: failed"}
    )
    |> Ash.create!()
  end

  defp form_data(overrides \\ %{}) do
    %{
      title: @attrs.title,
      description: @attrs.description,
      category: "headers",
      labels: "plugin=set, side=before",
      pipeline_text: @pipeline,
      tests_text: @tests
    }
    |> Map.merge(overrides)
  end

  defp submit(view, intent, data) do
    view
    |> form(@form, recipe: data)
    |> put_submitter("#recipe-#{intent}")
    |> render_submit()
  end

  defp list(tenant), do: Recipe.list_recipes!(authorize?: false, tenant: tenant.id)

  test "the table says each recipe's status in words and the size a model reads", %{
    conn: conn,
    owner: owner,
    tenant: tenant
  } do
    passing = recipe!(tenant, owner)
    stale = stale!(tenant, %{title: "An older tracing header"})

    view = open(conn, tenant)

    assert has_element?(view, "#tenant-nav-assistant_recipes[aria-current='page']")
    assert has_element?(view, "#tenant-recipes-section")
    assert has_element?(view, "a[data-help-topic=assistant_recipes]")
    assert has_element?(view, "#recipes-table #recipe-#{passing.id}", passing.title)
    assert has_element?(view, "#recipe-#{passing.id}", "tenant/add_the_standard_tracing_header")
    assert has_element?(view, "#recipe-#{passing.id}", "plugin=set")
    assert has_element?(view, "#recipe-#{passing.id}-status", "passes")
    refute has_element?(view, "#recipe-#{passing.id}-status", "stale")
    assert has_element?(view, "#recipe-#{stale.id}-status", "stale: sends the trace origin")
    assert has_element?(view, "#recipe-#{passing.id}", "this tenant")

    bytes =
      passing |> RecipeIndex.entry() |> RecipeIndex.text() |> Jason.encode!() |> byte_size()

    size = view |> element("#recipe-#{passing.id}-size") |> render()
    assert size =~ ContextSection.size(bytes)
    assert size =~ "#{bytes} bytes"

    # The shipped and plugin recipes are listed with their source, read-only,
    # with Copy to this tenant; the tenant's own come first.
    assert has_element?(view, "#recipes-table tr[data-source=shipped]", "shipped")

    assert has_element?(
             view,
             "#recipes-table #recipe-shipped-set_a_request_header",
             "checked at build"
           )

    assert has_element?(view, "#recipe-shipped-set_a_request_header-copy", "Copy to this tenant")
    assert has_element?(view, "#recipes-table tr[data-source=plugin]", "plugin response_cache")
    refute has_element?(view, "#recipe-shipped-set_a_request_header-replaced")

    first = view |> element("#recipes-table tbody tr:first-child") |> render()
    assert first =~ "recipe-#{passing.id}"
  end

  test "with no recipe of its own, the tenant is told the shipped ones are there", %{
    conn: conn,
    tenant: tenant
  } do
    view = open(conn, tenant)

    assert has_element?(
             view,
             "#recipes-empty",
             "shipped and plugin recipes below are always available"
           )

    assert has_element?(view, "#recipes-table #recipe-shipped-set_a_request_header")

    assert has_element?(
             view,
             "#recipes-table #recipe-shipped-validate-refuse_a_request_whose_json_body_does_not_match_a_schema"
           )
  end

  test "Copy to this tenant fills the editor from a shipped recipe, and the copy replaces it", %{
    conn: conn,
    tenant: tenant
  } do
    view = open(conn, tenant)

    view |> element("#recipe-shipped-set_a_request_header-copy") |> render_click()
    assert has_element?(view, "#recipe-editor", "New recipe")

    assert has_element?(
             view,
             "#{@form} input[name='recipe[title]'][value='Set a request header']"
           )

    assert has_element?(
             view,
             "#{@form} input[name='recipe[labels]'][value='part=request_headers, plugin=set, side=before']"
           )

    assert view |> element("#{@form} textarea[name='recipe[pipeline_text]']") |> render() =~
             "X-Team"

    assert view |> element("#{@form} textarea[name='recipe[tests_text]']") |> render() =~
             "sends X-Team shop upstream"

    # Saved under the shipped title: the same slug, so the tenant's wins.
    submit(view, "save", form_data(%{title: "Set a request header", description: "Our way."}))
    refute has_element?(view, @form)
    assert [copied] = list(tenant)
    assert copied.slug == "set_a_request_header"

    assert has_element?(
             view,
             "#recipe-shipped-set_a_request_header-replaced",
             "replaced by this tenant's"
           )

    assert %{slug: "tenant/set_a_request_header"} =
             RecipeIndex.fetch("set_a_request_header", tenant.id)

    assert %{slug: "set_a_request_header"} = RecipeIndex.fetch("set_a_request_header")
  end

  test "New, Check and Save keep a recipe whose tests pass", %{conn: conn, tenant: tenant} do
    view = open(conn, tenant)
    assert has_element?(view, "#recipes-empty")

    view |> element("#recipe-new") |> render_click()
    assert has_element?(view, @form)
    assert has_element?(view, "#recipe-editor [data-events=recipe_pipeline]")
    assert has_element?(view, "#recipe-editor [data-events=recipe_tests]")

    submit(view, "check", form_data())
    assert has_element?(view, "#recipe-check-result[data-outcome=passed]")
    assert list(tenant) == []

    submit(view, "save", form_data())
    refute has_element?(view, @form)

    assert [recipe] = list(tenant)
    assert recipe.slug == "add_the_standard_tracing_header"
    assert recipe.category == :headers
    assert recipe.labels == %{"plugin" => "set", "side" => "before"}
    refute recipe.stale
    assert has_element?(view, "#recipe-#{recipe.id}-status", "passes")
  end

  test "a failing check is shown with its message and the save refused", %{
    conn: conn,
    tenant: tenant
  } do
    view = open(conn, tenant)
    view |> element("#recipe-new") |> render_click()

    submit(view, "check", form_data(%{tests_text: @failing_tests}))
    assert has_element?(view, "#recipe-check-result[data-outcome=failed]")
    assert has_element?(view, "#recipe-check-result", "Not every test of the recipe passes")
    assert has_element?(view, "#recipe-check-result", "sends the trace origin upstream")

    submit(view, "save", form_data(%{tests_text: @failing_tests}))
    assert has_element?(view, @form)
    assert has_element?(view, "#recipe-check-result[data-outcome=failed]")
    assert list(tenant) == []
  end

  test "a field the form cannot read is refused under the field", %{conn: conn, tenant: tenant} do
    view = open(conn, tenant)
    view |> element("#recipe-new") |> render_click()

    submit(view, "save", form_data(%{labels: "plugin"}))
    assert has_element?(view, @form, "write each label as name=value")

    submit(view, "save", form_data(%{tests_text: String.duplicate("#", 2_100)}))
    assert has_element?(view, "#recipe-tests-bytes", "over the limit")
    assert has_element?(view, "#recipe-tests-error", "at most 2048 bytes")
    assert list(tenant) == []
  end

  test "Edit changes a recipe and Delete removes it", %{conn: conn, owner: owner, tenant: tenant} do
    recipe = recipe!(tenant, owner)
    view = open(conn, tenant)

    view |> element("#recipe-edit-#{recipe.id}") |> render_click()
    assert has_element?(view, "#recipe-editor", "Edit recipe")
    assert has_element?(view, "#{@form} input[name='recipe[title]'][value='#{recipe.title}']")

    submit(view, "save", form_data(%{title: "Add the platform tracing header"}))
    refute has_element?(view, @form)
    assert [edited] = list(tenant)
    assert edited.id == recipe.id
    assert edited.slug == "add_the_platform_tracing_header"
    assert has_element?(view, "#recipe-#{recipe.id}", "Add the platform tracing header")

    view |> element("#recipe-delete-#{recipe.id}") |> render_click()
    assert list(tenant) == []
    refute has_element?(view, "#recipe-#{recipe.id}")
    assert has_element?(view, "#recipes-empty")
  end

  test "History shows the recipe's versions, without Restore", %{
    conn: conn,
    owner: owner,
    tenant: tenant
  } do
    recipe = recipe!(tenant, owner)
    view = open(conn, tenant)

    view |> element("#recipe-history-#{recipe.id}") |> render_click()
    assert has_element?(view, "#recipe-history #recipe-version-history-#{recipe.id}")
    assert has_element?(view, "#recipe-history", "create")
    refute has_element?(view, "#recipe-history button[phx-click=restore_version]")

    view |> element("#recipe-history-close") |> render_click()
    refute has_element?(view, "#recipe-history")
  end

  test "Try a search shows the tenant's recipe first", %{conn: conn, owner: owner, tenant: tenant} do
    recipe!(tenant, owner)
    view = open(conn, tenant)

    view
    |> form("#recipe-search-form", search: %{words: "standard tracing header"})
    |> render_submit()

    assert has_element?(
             view,
             "#recipe-search-result-1[data-slug='tenant/add_the_standard_tracing_header']",
             "this tenant"
           )

    view
    |> form("#recipe-search-form", search: %{words: "zzzqqq"})
    |> render_submit()

    assert has_element?(view, "#recipe-search-empty")
  end

  test "a member who is not a tenant admin reads the recipes without controls", %{
    owner: owner,
    tenant: tenant
  } do
    recipe = recipe!(tenant, owner)
    viewer = create_user(%{})
    create_membership(viewer, tenant, "log_viewer")

    # The tenant page admits tenant admins and super admins only, so the
    # read-only view is the component's, rendered for the member.
    document =
      render_component(RecipesSection,
        id: "tenant-recipes-section",
        tenant: tenant,
        current_user: viewer,
        is_tenant_admin: false
      )
      |> LazyHTML.from_fragment()

    refute Enum.empty?(LazyHTML.query(document, "#recipe-#{recipe.id}"))
    assert Enum.empty?(LazyHTML.query(document, "#recipe-new"))
    assert Enum.empty?(LazyHTML.query(document, "#recipe-shipped-set_a_request_header-copy"))
    assert Enum.empty?(LazyHTML.query(document, "#recipe-edit-#{recipe.id}"))
    assert Enum.empty?(LazyHTML.query(document, "#recipe-delete-#{recipe.id}"))
    refute Enum.empty?(LazyHTML.query(document, "#recipe-history-#{recipe.id}"))
    refute Enum.empty?(LazyHTML.query(document, "#recipe-search-form"))
  end

  test "Save as recipe on a pipeline with tests lands in the filled editor", %{
    conn: conn,
    tenant: tenant
  } do
    # The MCP action is a conversation key's; the page reads it as the user.
    {:ok, %{saved: true, pipeline_id: pipeline_id}} =
      PipelinesTools
      |> Ash.ActionInput.for_action(:save_pipeline_text, %{text: @pipeline, tests: @tests},
        actor: member_with_key(tenant, :tenant_admin),
        tenant: tenant.id
      )
      |> Ash.run_action()

    {:ok, list_view, _html} = live(conn, "/pipelines?pipelines_view=table")
    render_click(list_view, "toggle_expand", %{"id" => pipeline_id})
    link = "#pipeline-details-save-recipe-#{pipeline_id}"
    assert has_element?(list_view, link)

    href =
      list_view
      |> element(link)
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute("href")
      |> hd()

    assert href =~ "recipe_from=#{pipeline_id}"

    {:ok, view, _html} = live(conn, href)

    assert has_element?(view, "#tenant-recipes-section #{@form}")
    assert has_element?(view, "#{@form} input[name='recipe[title]'][value='orders trace header']")

    assert has_element?(
             view,
             "#{@form} textarea[name='recipe[pipeline_text]']",
             "X-Trace-Origin"
           )

    assert has_element?(
             view,
             "#{@form} textarea[name='recipe[tests_text]']",
             "sends the trace origin upstream"
           )

    # The editor's texts are the pipeline's as stored; Save posts them.
    [pipeline_text] =
      view
      |> element("#{@form} textarea[name='recipe[pipeline_text]']")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()
      |> List.wrap()

    [tests_text] =
      view
      |> element("#{@form} textarea[name='recipe[tests_text]']")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()
      |> List.wrap()

    submit(
      view,
      "save",
      form_data(%{
        title: "orders trace header",
        pipeline_text: String.trim_leading(pipeline_text, "\n"),
        tests_text: String.trim_leading(tests_text, "\n")
      })
    )

    refute has_element?(view, @form)
    assert [recipe] = list(tenant)
    assert recipe.source_pipeline_id == pipeline_id
    assert recipe.pipeline_text =~ "X-Trace-Origin"
  end
end
