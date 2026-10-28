defmodule AlterneraProxyWeb.Tests.TestsListDraftBadgeTest do
  @moduledoc """
  The tests list marks a test whose shared draft has unsaved changes
  (feature 055): a Draft badge naming who changed it, and Discard, which
  drops the draft for everyone.
  """

  # async: false — the draft is made through an editing session, which is
  # registered in the application-wide registry.
  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Editing.Draft
  alias AlterneraProxy.Editing.Session
  alias AlterneraProxy.Editing.Sessions
  alias AlterneraProxy.SystemActor
  alias AlterneraProxy.Testing.Test

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Draft badge #{System.unique_integer([:positive])}"})
    user = create_user(%{name: "Ada", current_tenant_id: tenant.id})

    rec =
      Test
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "Orders mock",
        type: :mock,
        enabled: true,
        priority: 50,
        status_code: 200,
        response_text_body: "{}",
        conditions: %{"0" => %{"type" => "method", "value" => "GET"}}
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    key = Sessions.key(tenant.id, :test, rec.id)
    {:ok, session} = Sessions.open(key, idle_ms: 60_000)
    {:ok, client, _snap} = Session.join(session, user)

    {:ok, _rev} =
      Session.apply(session, client, %{
        "type" => "set_field",
        "field" => "status_code",
        "value" => 404
      })

    :ok = Session.leave(session, client)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(AlterneraProxy.Editing.SessionSupervisor, pid)
    end)

    {:ok, conn: log_in_user(conn, user), tenant: tenant, rec: rec}
  end

  test "a test with unsaved changes shows Draft, and Discard drops the draft", ctx do
    {:ok, view, _html} = live(ctx.conn, "/tests?tests_view=table")

    assert has_element?(view, "#test-draft-#{ctx.rec.id}", "Draft")
    assert view |> element("#test-draft-#{ctx.rec.id}") |> render() =~ "Unsaved changes by Ada"

    view |> element("#test-discard-draft-#{ctx.rec.id}-confirm") |> render_click()

    refute has_element?(view, "#test-draft-#{ctx.rec.id}")

    draft =
      Draft
      |> Ash.Query.for_read(:by_key, %{kind: :test, document_id: ctx.rec.id})
      |> Ash.read_one!(actor: SystemActor.new(), tenant: ctx.tenant.id)

    assert draft == nil or draft.dirty == false
  end
end
