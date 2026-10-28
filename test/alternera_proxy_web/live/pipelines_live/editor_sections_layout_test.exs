defmodule AlterneraProxyWeb.PipelinesLive.EditorSectionsLayoutTest do
  @moduledoc """
  The pipeline editor's stored sections (spec 056 S1):

    * four lists, top to bottom, `#pipeline-list-before`,
      `#pipeline-list-implementation`, `#pipeline-list-after` and
      `#pipeline-list-on_error`, and no flow divider;
    * Implementation's state, `#pipeline-section-implementation`'s
      `data-state`: `continue`, `upstream`, `none` (own steps that can make
      the response) or `empty` (nothing there makes it);
    * a new pipeline starts as `[Upstream]` (no host yet: the forward
      proxy) and, while untouched, follows the host pattern typed; an
      edited one does not;
    * switching Continue to Upstream (delete the card, add Upstream from
      Implementation's picker) keeps Before and After;
    * own steps keep Implementation's picker and are offered response
      targets; Before does not offer them, After does.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines.Pipeline

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Sections Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "sections_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp create_pipeline(tenant, sections) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "Sections #{System.unique_integer([:positive])}",
          host_pattern: "sections.example.com",
          priority: 50
        },
        sections
      ),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp header(id),
    do: %{
      "id" => id,
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "add" => %{"X-A" => "1"}}]}
    }

  defp produce(id),
    do: %{
      "id" => id,
      "plugin" => "script",
      "settings" => %{"language" => "lua", "source" => ~s|return "made"|}
    }

  defp continue_step, do: %{"id" => "continue", "plugin" => "continue"}
  defp upstream_step, do: %{"id" => "upstream", "plugin" => "upstream"}

  defp attribute(html, selector, name) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> LazyHTML.attribute(name)
    |> List.first()
  end

  defp mode_state(html), do: attribute(html, "#pipeline-section-implementation", "data-state")

  defp reverse_site!(tenant) do
    AlterneraProxy.ReverseProxyTestHelpers.set_tenant_reverse_proxy!(tenant, true)

    AlterneraProxy.ReverseProxyTestHelpers.create_reverse_site!(tenant,
      hostname: "layered.example.test",
      upstream_port: 9
    )
  end

  defp type_host(view, host) do
    view
    |> form("#pipeline-editor-form", %{"pipeline" => %{"name" => "N", "host_pattern" => host}})
    |> render_change()
  end

  test "four lists and no flow divider", %{conn: conn, tenant: tenant} do
    pipeline =
      create_pipeline(tenant, %{
        before: [header("a")],
        implementation: [continue_step()],
        after: [header("b")]
      })

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

    for list <- ~w(before implementation after on_error) do
      assert has_element?(view, "#pipeline-list-#{list}")
    end

    assert has_element?(view, "#pipeline-step-before-0")
    assert has_element?(view, "#pipeline-step-implementation-0[data-plugin='continue']")
    assert has_element?(view, "#pipeline-step-after-0")
    refute has_element?(view, "#pipeline-list-flow")
    refute has_element?(view, "#pipeline-flow-pivot")
    refute has_element?(view, "#pipeline-add-step-flow-request")
  end

  test "Implementation's four states", %{conn: conn, tenant: tenant} do
    for {implementation, state} <- [
          {[continue_step()], "continue"},
          {[upstream_step()], "upstream"},
          {[produce("make")], "none"},
          {[header("a")], "empty"},
          {[], "empty"}
        ] do
      pipeline = create_pipeline(tenant, %{implementation: implementation})
      {:ok, view, html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      assert mode_state(html) == state,
             "expected #{state} for #{inspect(Enum.map(implementation, & &1["plugin"]))}"

      refute has_element?(view, "#pipeline-implementation-mode")
      assert has_element?(view, "#pipeline-implementation-empty") == (state == "empty")
      # Only a pivot hides Implementation's picker.
      assert has_element?(view, "#pipeline-add-step-implementation") ==
               state in ["none", "empty"]
    end
  end

  test "a new pipeline starts as [Upstream] and follows the host typed", %{
    conn: conn,
    tenant: tenant
  } do
    reverse_site!(tenant)

    {:ok, view, html} = live(conn, "/pipelines/new")
    # No host yet: the forward proxy's default.
    assert mode_state(html) == "upstream"
    assert has_element?(view, "#pipeline-step-implementation-0[data-plugin='upstream']")

    assert mode_state(type_host(view, "layered.example.test")) == "continue"
    assert has_element?(view, "#pipeline-step-implementation-0[data-plugin='continue']")
    assert mode_state(type_host(view, "api.example.com")) == "upstream"
  end

  test "an edited new pipeline does not follow the host", %{conn: conn, tenant: tenant} do
    reverse_site!(tenant)

    {:ok, view, _html} = live(conn, "/pipelines/new")

    view
    |> element("#pipeline-add-step-before")
    |> render_change(%{
      "_target" => ["add_step", "before"],
      "add_step" => %{"before" => "rewrite"}
    })

    assert has_element?(view, "#pipeline-step-before-0")
    assert mode_state(type_host(view, "layered.example.test")) == "upstream"
  end

  test "a Continue chosen on a new pipeline is kept when the host is typed after it", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, "/pipelines/new")

    # The forward proxy's [Upstream] swapped for a Continue by hand: a
    # default elsewhere, but not this host's, so a choice.
    view |> element("#pipeline-step-implementation-0-remove") |> render_click()

    view
    |> element("#pipeline-add-step-implementation")
    |> render_change(%{
      "_target" => ["add_step", "implementation"],
      "add_step" => %{"implementation" => "continue"}
    })

    assert mode_state(type_host(view, "api.example.com")) == "continue"
    assert has_element?(view, "#pipeline-step-implementation-0[data-plugin='continue']")
  end

  test "switching Continue to Upstream keeps Before and After", %{conn: conn, tenant: tenant} do
    pipeline =
      create_pipeline(tenant, %{
        before: [header("a")],
        implementation: [continue_step()],
        after: [header("b")]
      })

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

    html = view |> element("#pipeline-step-implementation-0-remove") |> render_click()
    assert mode_state(html) == "empty"

    html =
      view
      |> element("#pipeline-add-step-implementation")
      |> render_change(%{
        "_target" => ["add_step", "implementation"],
        "add_step" => %{"implementation" => "upstream"}
      })

    assert mode_state(html) == "upstream"
    assert has_element?(view, "#pipeline-step-implementation-0[data-plugin='upstream']")
    assert has_element?(view, "#pipeline-step-before-0[data-plugin='rewrite']")
    assert has_element?(view, "#pipeline-step-after-0[data-plugin='rewrite']")
  end

  describe "pickers and response targets" do
    defp offers_response_targets?(view, card) do
      view
      |> element("##{card}")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("option[value='response_body'], option[value='response_status']")
      |> Enum.any?()
    end

    test "own steps keep Implementation's picker and are offered response targets", %{
      conn: conn,
      tenant: tenant
    } do
      own = create_pipeline(tenant, %{implementation: [produce("make")]})
      {:ok, view, _html} = live(conn, "/pipelines/#{own.id}/edit")

      assert has_element?(view, "#pipeline-add-step-implementation")
      assert offers_response_targets?(view, "pipeline-step-implementation-0")
      # A pivot cannot stand beside the own step: the picker offers none.
      refute has_element?(view, "#pipeline-add-step-implementation option[value='continue']")

      pivot = create_pipeline(tenant, %{implementation: [continue_step()]})
      {:ok, view, _html} = live(conn, "/pipelines/#{pivot.id}/edit")
      refute has_element?(view, "#pipeline-add-step-implementation")
    end

    test "Before does not offer response targets, After does", %{conn: conn, tenant: tenant} do
      pipeline =
        create_pipeline(tenant, %{
          before: [produce("first")],
          implementation: [continue_step()],
          after: [produce("last")]
        })

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      assert has_element?(view, "#pipeline-add-step-before")
      assert has_element?(view, "#pipeline-add-step-after")
      assert has_element?(view, "#pipeline-add-step-on_error")
      refute offers_response_targets?(view, "pipeline-step-before-0")
      assert offers_response_targets?(view, "pipeline-step-after-0")
    end
  end
end
