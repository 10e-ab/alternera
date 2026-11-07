defmodule AlterneraProxyWeb.TenantShowRedactionGatingTest do
  @moduledoc """
  Redaction patterns do nothing until `redaction_enabled` is ticked, but the
  form let you type headers and regexes into the fields regardless. A filled-in
  form reads as "sensitive data is being removed" when in fact nothing is —
  a silent false sense of security about exactly the data you cared enough to
  configure.

  The fields are now locked until the flag is on. They are `readonly` rather
  than `disabled` deliberately: a disabled input submits no value, so saving
  with the flag off would run parse_list_field/1 over a missing param and wipe
  patterns the tenant had already configured.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxyWeb.TenantShow.SettingsTab

  describe "redaction_editable?/1" do
    test "false when the enable flag is unticked" do
      refute SettingsTab.redaction_editable?(%{"redaction_enabled" => "false"})
    end

    test "false when the flag is absent entirely" do
      # An unticked checkbox submits no value at all, so absence must read as
      # off rather than crashing or defaulting to editable.
      refute SettingsTab.redaction_editable?(%{})
    end

    test "true only when the flag is ticked" do
      assert SettingsTab.redaction_editable?(%{"redaction_enabled" => "true"})
    end
  end

  describe "the redaction form in the browser" do
    setup %{conn: conn} do
      unique_id = System.unique_integer([:positive])
      tenant = create_tenant(%{})

      user =
        create_user(%{
          email: "redaction-gate-#{unique_id}@test.com",
          current_tenant_id: tenant.id
        })

      %{tenant: tenant, conn: log_in_user(conn, user)}
    end

    test "the pattern fields are locked while redaction is off", ctx do
      {view, html} = open_redaction_form(ctx)

      # Scoped to the specific textareas rather than a page-wide "readonly"
      # substring, so an unrelated readonly input elsewhere in Settings cannot
      # make these pass or fail for the wrong reason.
      for field <- ~w(redact_headers redact_query_params redact_body_patterns) do
        assert has_element?(view, "textarea[name='form[#{field}]'][readonly]")
      end

      assert html =~ "nothing is"
    end

    test "ticking the flag unlocks them", ctx do
      {view, _html} = open_redaction_form(ctx)
      assert has_element?(view, "textarea[name='form[redact_headers]'][readonly]")

      view
      |> form("#tenant-settings-form", form: %{"redaction_enabled" => "true"})
      |> render_change()

      for field <- ~w(redact_headers redact_query_params redact_body_patterns) do
        assert has_element?(view, "textarea[name='form[#{field}]']")
        refute has_element?(view, "textarea[name='form[#{field}]'][readonly]")
      end
    end

    test "Load Defaults is refused while redaction is off", ctx do
      # The button is disabled, but disabling only hides the affordance — the
      # event can still be pushed, and it writes the very fields the lock
      # covers. Driven at the component because it is phx-target={@myself}.
      form_data = %{
        "redaction_enabled" => "false",
        "redact_headers" => "authorization",
        "redact_query_params" => "",
        "redact_body_patterns" => ""
      }

      socket =
        %Phoenix.LiveView.Socket{}
        |> Phoenix.Component.assign(:form_data, form_data)
        |> Phoenix.Component.assign(:tenant, ctx.tenant)

      assert {:noreply, unchanged} =
               SettingsTab.handle_event("load_defaults", %{"section" => "redaction"}, socket)

      assert unchanged.assigns.form_data == form_data
    end

    test "the locked fields still submit, so existing patterns are not wiped", ctx do
      # This is what `disabled` would have broken. Configure patterns while the
      # flag is off, open the page, save a change elsewhere on it, and the
      # patterns must survive and still be in the form.
      {:ok, _} =
        ctx.tenant
        |> Ash.Changeset.for_update(:update, %{
          redact_headers: ["authorization", "cookie"],
          redact_query_params: ["token"]
        })
        |> Ash.update(authorize?: false)

      {view, _html} = open_redaction_form(ctx)

      for field <- ~w(redact_headers redact_query_params redact_body_patterns) do
        refute has_element?(view, "textarea[name='form[#{field}]'][disabled]")
      end

      view
      |> form("#tenant-settings-form", form: %{"mask_headers" => "x-other"})
      |> render_submit()

      assert has_element?(view, "textarea[name='form[redact_headers]']", "authorization")
      assert has_element?(view, "textarea[name='form[redact_headers]']", "cookie")

      updated = Ash.get!(AlterneraProxy.Accounts.Tenant, ctx.tenant.id, authorize?: false)
      assert updated.mask_headers == ["x-other"]
      assert updated.redact_headers == ["authorization", "cookie"]
      assert updated.redact_query_params == ["token"]
      refute updated.redaction_enabled
    end
  end

  defp open_redaction_form(ctx) do
    {:ok, view, html} = live(ctx.conn, "/tenants/#{ctx.tenant.id}?tenants_tab=privacy")
    {view, html}
  end
end
