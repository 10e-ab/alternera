defmodule AlterneraWeb.RequestLive.DraftTokensTest do
  @moduledoc """
  "Call it from outside" on a request's Pipeline drafts tab: who sees it,
  making a token, which is shown once, ending one, and what a closed request
  says. And the site's Accept draft calls switch it points to.
  """

  use AlterneraWeb.ConnCase, async: true

  import Alternera.DraftTokenFixtures
  import Alternera.SpecsFixtures, only: [member: 2]
  import Alternera.TestHelpers
  import AlterneraWeb.WorkbenchHelpers, only: [open_workbench: 2]
  import Phoenix.LiveViewTest

  alias Alternera.Pipelines.DraftTokens
  alias Alternera.Proxy.DraftCall

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = member(tenant, "tenant_admin")
    pipeline = pipeline!(tenant, "orders.test", [respond("live")])
    request = request!(tenant, admin, [pipeline])

    %{
      conn: conn,
      tenant: tenant,
      admin: admin,
      request: request,
      pipeline: pipeline,
      draft: draft!(request, admin, pipeline, %{})
    }
  end

  defp open(ctx, user, query \\ "?tab=draft") do
    {:ok, view, _html} = live(log_in_user(ctx.conn, user), "/requests/#{ctx.request.id}#{query}")
    view
  end

  defp card(view), do: element(view, "#request-draft-tokens")

  defp rows(ctx, user) do
    {:ok, rows} = DraftTokens.for_request(ctx.tenant.id, ctx.request.id, user)
    rows
  end

  test "makes a token, shows its header once, and ends it", ctx do
    view = open(ctx, ctx.admin)
    assert render(card(view)) =~ "No reverse site accepts draft calls"

    html =
      view
      |> form("#request-draft-tokens-form", token: %{name: "My laptop", days: "14"})
      |> render_submit()

    assert [token] = Regex.run(~r/alternera_dt_[\w-]{43}/, html)
    assert html =~ "Alternera-Draft: "
    assert [%{state: :working, mine?: true, token: row}] = rows(ctx, ctx.admin)
    assert row.token_hash == DraftCall.hash(token)
    assert DateTime.diff(row.expires_at, DateTime.utc_now(), :hour) in 334..336

    view |> element("#request-draft-tokens-dismiss") |> render_click()
    refute render(view) =~ token
    refute render(open(ctx, ctx.admin)) =~ token

    view |> element("#request-draft-tokens-end-#{row.id}") |> render_click()
    assert render(card(view)) =~ "Ended"
    assert [%{state: :ended}] = rows(ctx, ctx.admin)
  end

  test "a new one of the same person takes the first one's place", ctx do
    view = open(ctx, ctx.admin)

    for name <- ["First", "Second"],
        do: view |> form("#request-draft-tokens-form", token: %{name: name}) |> render_submit()

    assert [%{state: :working, token: %{name: "Second"}}, %{state: :ended}] = rows(ctx, ctx.admin)
    assert render(card(view)) =~ "a new one took its place"
  end

  test "a name that is missing is refused with the reason", ctx do
    view = open(ctx, ctx.admin)
    view |> form("#request-draft-tokens-form", token: %{name: ""}) |> render_submit()
    assert has_element?(view, "#request-draft-tokens-error", "No token was made")
    assert rows(ctx, ctx.admin) == []
  end

  test "a developer ends their own and not another's; a log viewer sees none", ctx do
    developer = member(ctx.tenant, "developer")
    token!(ctx.tenant, ctx.admin, ctx.request)
    token!(ctx.tenant, developer, ctx.request)
    ids = Map.new(rows(ctx, developer), &{&1.mine?, &1.token.id})

    view = open(ctx, developer)
    assert has_element?(view, "#request-draft-tokens-end-#{ids[true]}")
    refute has_element?(view, "#request-draft-tokens-end-#{ids[false]}")

    # Sent anyway, it is refused by the token's own policy.
    view |> card() |> render()

    view
    |> with_target("#request-draft-tokens")
    |> render_click("end_token", %{"id" => ids[false]})

    assert Enum.all?(rows(ctx, developer), &(&1.state == :working))

    viewer = member(ctx.tenant, "log_viewer")
    refute has_element?(open(ctx, viewer), "#request-draft-tokens")
  end

  test "Last saved version is offered with release control alone", ctx do
    refute has_element?(open(ctx, ctx.admin), "#request-draft-tokens-kind")
    release_control!(ctx.tenant, true)
    view = open(ctx, ctx.admin)

    view
    |> form("#request-draft-tokens-form", token: %{name: "Saved", kind: "saved"})
    |> render_submit()

    assert [%{token: %{kind: :saved, intake_id: nil}}] = rows(ctx, ctx.admin)
  end

  test "a token that still works is shown and ended once the last draft is gone", ctx do
    token!(ctx.tenant, ctx.admin, ctx.request)
    ctx.request |> Ecto.Changeset.change(status: :in_progress) |> Alternera.Repo.update!()
    Ash.destroy!(ctx.draft, authorize?: false, tenant: ctx.tenant.id)
    [%{token: %{id: id}}] = rows(ctx, ctx.admin)

    view = open(ctx, ctx.admin)
    refute has_element?(view, "#request-draft-tokens.hidden")
    refute has_element?(view, "#request-draft-tokens-form")
    assert has_element?(view, "#request-draft-tokens-no-draft")
    assert has_element?(view, "#request-draft-tokens-row-#{id}", "Runs nothing")

    view |> element("#request-draft-tokens-end-#{id}") |> render_click()
    assert [%{state: :ended}] = rows(ctx, ctx.admin)
    refute has_element?(view, "#request-draft-tokens.hidden")
    assert has_element?(open(ctx, ctx.admin), "#request-draft-tokens.hidden")
  end

  test "a declined request makes none", ctx do
    ctx.request |> Ecto.Changeset.change(status: :declined) |> Alternera.Repo.update!()
    view = open(ctx, ctx.admin)
    refute has_element?(view, "#request-draft-tokens-form")
    assert render(card(view)) =~ "The request is closed"
  end

  describe "the reverse site's Accept draft calls" do
    setup ctx do
      # The page behind stores the admin's tenant as their own.
      _page = open(ctx, ctx.admin)

      view =
        ctx.conn
        |> log_in_user(ctx.admin)
        |> open_workbench("reverse-site:#{ctx.tenant.id}:new")

      %{view: view}
    end

    test "says that sign-in is needed while the switch is on without it", ctx do
      notice = "#p0-reverse-site-draft-calls-need-sign-in"
      refute has_element?(ctx.view, notice)

      ctx.view
      |> form("#p0-reverse-site-form", %{"site_form" => %{"accept_draft_calls" => "true"}})
      |> render_change()

      assert has_element?(ctx.view, notice)

      ctx.view
      |> element("#p0-reverse-site-sign-in [phx-value-mode='optional']")
      |> render_click()

      refute has_element?(ctx.view, notice)
    end

    test "is off by default, and named on the request's tab once it is on", ctx do
      box = "#p0-reverse-site-form input[type='checkbox'][name='site_form[accept_draft_calls]']"
      assert has_element?(ctx.view, box)
      refute has_element?(ctx.view, box <> "[checked]")

      ctx.view
      |> form("#p0-reverse-site-form", %{
        "site_form" => %{
          "name" => "Shop front",
          "hostnames" => "d#{System.unique_integer([:positive])}.alternera-test.example",
          "upstream_scheme" => "http",
          "upstream_host" => "upstream.internal",
          "upstream_port" => "8080",
          "accept_draft_calls" => "true"
        }
      })
      |> render_change()

      ctx.view |> element("#wb-reverse-site-save") |> render_click()

      # Every draft call is refused there until its clients sign in.
      assert DraftTokens.accepting_sites(ctx.tenant.id, ctx.admin) == []

      require Ash.Query

      Alternera.Proxy.ReverseSite
      |> Ash.Query.filter(name == "Shop front")
      |> Ash.read_one!(tenant: ctx.tenant.id, authorize?: false)
      |> Ash.Changeset.for_update(:update, %{sign_in: :optional}, authorize?: false)
      |> Ash.update!(tenant: ctx.tenant.id)

      assert DraftTokens.accepting_sites(ctx.tenant.id, ctx.admin) == ["Shop front"]
      assert has_element?(open(ctx, ctx.admin), "#request-draft-tokens-where", "Shop front")
    end
  end
end
