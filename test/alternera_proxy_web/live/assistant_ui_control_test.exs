defmodule AlterneraProxyWeb.AssistantUiControlTest do
  @moduledoc """
  The assistant points and the user clicks (spec 058, R1–R4): the agent's
  `app:` links render live in the sidebar, a form proposal renders as a
  card whose link opens the tenant's settings page that holds the section,
  filled in, and the page's own Save is the only write. `?group=` brings a settings card into
  view.

  The proposal is made by calling the conversation's server directly, as
  `propose_form_values` does; the agent's real MCP call is covered by
  `ConversationServerTest` with the `propose_form` fixture.
  """

  # async: false — the conversation's server runs under the application's
  # supervisor, and the assistant storage folder is set in the application env.
  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Assistant.Conversation
  alias AlterneraProxy.Assistant.Conversations
  alias AlterneraProxy.Assistant.ConversationServer
  alias AlterneraProxy.Assistant.Message
  alias AlterneraProxy.Assistant.UiForms
  alias AlterneraProxy.SystemActor

  @form "#tenant-settings-form"
  @input "#tenant-settings-form input[name='form[monitor_max_scan_rows]']"

  setup %{conn: conn} do
    dir = Path.join(System.tmp_dir!(), "assistant_ui_#{System.unique_integer([:positive])}")
    previous = Application.get_env(:alternera_proxy, :storage_paths)

    Application.put_env(
      :alternera_proxy,
      :storage_paths,
      Keyword.put(previous, :assistant_dir, dir)
    )

    on_exit(fn ->
      Application.put_env(:alternera_proxy, :storage_paths, previous)
      File.rm_rf(dir)
    end)

    tenant = create_tenant()
    admin = create_user(%{is_super_admin: true, name: "Ada", current_tenant_id: tenant.id})

    admin =
      admin
      |> Ash.Changeset.for_update(:update_assistant_preferences, %{assistant_sidebar_open: true})
      |> Ash.update!(authorize?: false)

    {:ok, conversation} = Conversation.start(%{tenant_id: tenant.id}, actor: admin)
    {:ok, server} = Conversations.open(conversation.id)

    on_exit(fn ->
      if Process.alive?(server),
        do:
          DynamicSupervisor.terminate_child(
            AlterneraProxy.Assistant.ConversationSupervisor,
            server
          )
    end)

    {:ok,
     conn: log_in_user(conn, admin),
     admin: admin,
     tenant: tenant,
     conversation: conversation,
     server: server}
  end

  defp propose(ctx, form, fields) do
    {:ok, prepared} = UiForms.prepare(form, fields, ctx.tenant, :config_only)
    {:ok, proposal_id} = ConversationServer.propose(ctx.server, prepared)
    ConversationServer.fill_param(ctx.conversation.id, proposal_id)
  end

  defp fill_path(ctx, param),
    do: ~p"/tenants/#{ctx.tenant.id}?#{[tenants_tab: "settings", assistant_fill: param]}"

  test "the agent's app: links are live in the sidebar; any other link stays text", ctx do
    Message.append(
      %{
        conversation_id: ctx.conversation.id,
        kind: :assistant,
        text:
          "Open [Rate limiting](app:/tenants/{tenant}?tenants_tab=settings&group=rate_limits) " <>
            "but not [Admin](app:/admin)."
      },
      actor: SystemActor.new()
    )

    {:ok, view, _html} = live(ctx.conn, ~p"/monitor")
    render_async(view, 5_000)

    link = "#assistant-sidebar a[data-assistant-link]"
    assert has_element?(view, link, "Rate limiting")

    assert has_element?(
             view,
             "#{link}[href='/tenants/#{ctx.tenant.id}?tenants_tab=settings&group=rate_limits']"
           )

    refute has_element?(view, link, "Admin")
    assert render(view) =~ "[Admin](app:/admin)"
  end

  test "a proposal card opens the form filled in; Save is the only write", ctx do
    propose(ctx, "tenant_settings.monitor", %{"monitor_max_scan_rows" => 4321})

    {:ok, view, _html} = live(ctx.conn, ~p"/monitor")
    render_async(view, 5_000)

    card = "#assistant-sidebar [data-kind='proposal']"
    assert has_element?(view, card, "monitor_max_scan_rows: (empty) → 4321")
    assert has_element?(view, card, "Nothing is saved until you save the form.")

    {:ok, page, _html} =
      view
      |> element("#{card} a", "Open the form with these values")
      |> render_click()
      |> follow_redirect(ctx.conn)

    assert has_element?(page, @form)
    assert has_element?(page, "#{@input}[value='4321']")
    assert has_element?(page, "#assistant-fill-notice", "The assistant filled in Monitor")

    # The card now says it was opened; its button is gone.
    assert has_element?(page, "#{card} [id^='assistant-proposal-opened-']", "Opened in the form")
    refute has_element?(page, "#{card} a", "Open the form with these values")
    assert has_element?(page, "#assistant-fill-changes", "monitor_max_scan_rows: (empty) → 4321")

    # Not yet written.
    assert Ash.get!(Tenant, ctx.tenant.id, authorize?: false).monitor_max_scan_rows != 4321

    page |> form(@form) |> render_submit()

    refute has_element?(page, "#assistant-fill-notice")
    assert has_element?(page, "#tenant-settings-unsaved", "No unsaved changes")
    assert Ash.get!(Tenant, ctx.tenant.id, authorize?: false).monitor_max_scan_rows == 4321
  end

  test "discarding puts back what the form held before", ctx do
    param = propose(ctx, "tenant_settings.monitor", %{"monitor_max_scan_rows" => 4321})

    {:ok, page, _html} = live(ctx.conn, fill_path(ctx, param))
    render_async(page, 5_000)
    assert has_element?(page, "#{@input}[value='4321']")

    page |> element("#assistant-fill-discard") |> render_click()

    refute has_element?(page, "#assistant-fill-notice")
    assert has_element?(page, @form)
    refute has_element?(page, "#{@input}[value='4321']")
    assert_push_event(page, "assistant:clear_filled", %{form: "tenant-settings-form"})
  end

  test "the page's Discard ends the fill and writes nothing", ctx do
    param = propose(ctx, "tenant_settings.monitor", %{"monitor_max_scan_rows" => 4321})

    {:ok, page, _html} = live(ctx.conn, fill_path(ctx, param))
    render_async(page, 5_000)
    page |> element("#tenant-settings-discard") |> render_click()

    refute has_element?(page, "#assistant-fill-notice")
    refute has_element?(page, "#{@input}[value='4321']")
    assert Ash.get!(Tenant, ctx.tenant.id, authorize?: false).monitor_max_scan_rows != 4321
  end

  test "a proposal opens once; its link again says it is gone", ctx do
    param = propose(ctx, "tenant_settings.monitor", %{"monitor_max_scan_rows" => 4321})

    {:ok, page, _html} = live(ctx.conn, fill_path(ctx, param))
    render_async(page, 5_000)
    {:ok, again, _html} = live(ctx.conn, fill_path(ctx, param))
    render_async(again, 5_000)

    refute has_element?(again, "#assistant-fill-notice")
    refute has_element?(again, "#{@input}[value='4321']")
  end

  test "another user cannot open the proposal", ctx do
    param = propose(ctx, "tenant_settings.monitor", %{"monitor_max_scan_rows" => 4321})

    other = create_user(%{is_super_admin: true, current_tenant_id: ctx.tenant.id})
    conn = log_in_user(build_conn(), other)

    {:ok, page, _html} = live(conn, fill_path(ctx, param))
    render_async(page, 5_000)
    refute has_element?(page, "#assistant-fill-notice")
    refute has_element?(page, "#{@input}[value='4321']")
  end

  test "?group= brings a settings card into view", ctx do
    {:ok, page, _html} =
      live(ctx.conn, ~p"/tenants/#{ctx.tenant.id}?tenants_tab=settings&group=monitor")

    render_async(page, 5_000)

    assert has_element?(page, "#settings-card-monitor")
    assert_push_event(page, "assistant:scroll_to", %{id: "settings-card-monitor"})
  end
end
