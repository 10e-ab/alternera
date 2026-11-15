defmodule AlterneraProxyWeb.PipelinesLive.EditorHostPatternTest do
  @moduledoc """
  The editor's host field: "Any host" is an explicit choice stored as `*`
  and never shown as the literal, and the field says what the pattern's
  `HostPattern` tier means (a suffix never matches its apex) or why it is
  refused (a glob, a regular expression or a port). The Private switch
  under it (`Pipelines.Private`) keeps the host.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines.Pipeline

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "u#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp create_pipeline!(tenant, host_pattern) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "Host #{System.unique_integer([:positive])}",
        host_pattern: host_pattern,
        priority: 100,
        enabled: true
      },
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp stored(pipeline),
    do: Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: pipeline.tenant_id)

  defp change_host(view, value) do
    view
    |> element("#pipeline-editor-form")
    |> render_change(%{"pipeline" => %{"host_pattern" => value}})
  end

  test "a stored * is shown as the Any host choice, never as the literal",
       %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline!(tenant, "*")
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    assert has_element?(view, "#pipeline-host-any[aria-checked='true']")

    assert has_element?(
             view,
             "#pipeline-host-any-note",
             "Checked on every request to this tenant"
           )

    refute has_element?(view, "#pipeline_host_pattern")
    assert has_element?(view, "input[type='hidden'][name='pipeline[host_pattern]'][value='*']")
  end

  test "choosing Any host saves *, and Specific hosts brings back what was typed",
       %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline!(tenant, "api.example.com")
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    assert has_element?(view, "#pipeline-host-specific[aria-checked='true']")
    refute has_element?(view, "#pipeline-host-any-note")

    view |> element("#pipeline-host-any") |> render_click()
    assert has_element?(view, "#pipeline-host-any-note")
    refute has_element?(view, "#pipeline_host_pattern")

    view |> element("#pipeline-host-specific") |> render_click()
    assert has_element?(view, "#pipeline_host_pattern[value='api.example.com']")

    view |> element("#pipeline-host-any") |> render_click()
    view |> element("#pipeline-editor-form") |> render_submit(%{"pipeline" => %{}})

    assert stored(pipeline).host_pattern == "*"
  end

  test "a suffix explains that it does not match its apex", %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline!(tenant, "*.example.com")
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    assert has_element?(
             view,
             "#pipeline-host-suffix-note",
             "Matches every host below example.com, not example.com itself."
           )

    assert has_element?(view, "#pipeline-host-help", "Match a port with a Port condition.")
    refute has_element?(view, "#pipeline-host-invalid")
  end

  test "a glob, a regular expression or a port is flagged and refused on save",
       %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline!(tenant, "api.example.com")
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    refute has_element?(view, "#pipeline-host-invalid")

    for {value, refusal} <- [
          {"api-*.example.com", "globs and regular expressions are not supported"},
          {"^api\\d+\\.example\\.com$", "globs and regular expressions are not supported"},
          {"api.example.com:8443", "match the port with a Port condition"}
        ] do
      change_host(view, value)
      assert has_element?(view, "#pipeline-host-invalid", refusal), value

      view
      |> element("#pipeline-editor-form")
      |> render_submit(%{"pipeline" => %{"host_pattern" => value}})

      assert stored(pipeline).host_pattern == "api.example.com", value
    end

    change_host(view, "api.example.com")
    refute has_element?(view, "#pipeline-host-invalid")
    refute has_element?(view, "#pipeline-host-suffix-note")
  end

  test "a malformed pattern is flagged and refused on save", %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline!(tenant, "api.example.com")
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    change_host(view, "**.example.com")
    assert has_element?(view, "#pipeline-host-invalid", "is not a host pattern")

    view
    |> element("#pipeline-editor-form")
    |> render_submit(%{"pipeline" => %{"host_pattern" => "**.example.com"}})

    assert stored(pipeline).host_pattern == "api.example.com"
  end

  test "the Private switch is saved and keeps the host", %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline!(tenant, "api.example.com")
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    refute has_element?(view, "#pipeline_private[checked]")

    view
    |> element("#pipeline-editor-form")
    |> render_submit(%{"pipeline" => %{"private" => "true"}})

    assert %{private: true, host_pattern: "api.example.com"} = stored(pipeline)

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    assert has_element?(view, "#pipeline_private[checked]")
    assert has_element?(view, "#pipeline-private-note", "Matches no request")
  end

  test "switching Private on sets the path label to [private] once",
       %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline!(tenant, "api.example.com")
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    switch = fn value ->
      view
      |> element("#pipeline-editor-form")
      |> render_change(%{
        "_target" => ["pipeline", "private"],
        "pipeline" => %{"private" => value}
      })
    end

    switch.("true")
    assert has_element?(view, "input[name='label_value_path'][value='[private]']")

    # The label is the user's after that: a change stays, and switching
    # Private off leaves it.
    view
    |> element("input[name='label_value_path']")
    |> render_blur(%{"key" => "path", "value" => "callee"})

    switch.("false")
    assert has_element?(view, "input[name='label_value_path'][value='callee']")

    switch.("true")
    view |> element("#pipeline-editor-form") |> render_submit(%{"pipeline" => %{}})

    assert %{private: true, labels: %{"path" => "[private]"}} = stored(pipeline)
  end
end
