defmodule Alternera.Alerts.BookTest do
  @moduledoc """
  Alerts (plan 072 phase 6): raising one tells the people with a part in
  the system and numbers it; the same sentence while it is open is the same
  alert; ending, taking, quiet and reopening; Before; and the header's
  count. The rules' settings are in `SettingsTest`.
  """

  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Accounts.MemberName
  alias Alternera.Alerts.About
  alias Alternera.Alerts.Book
  alias Alternera.Landscape.People
  alias Alternera.Landscape.Systems
  alias Alternera.SystemActor

  setup do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    {:ok, erp} = Systems.create(tenant.id, admin, %{key: "erp", name: "ERP"})
    %{tenant: tenant, admin: admin, erp: erp}
  end

  defp raise_one(ctx, attrs \\ %{}) do
    Book.raise_alert(
      ctx.erp.tenant_id,
      [About.system(ctx.erp)],
      SystemActor.new(),
      Map.merge(
        %{
          "title" => "Orders are not reaching the ERP",
          "raised_by_kind" => :pipeline,
          "raised_by" => "orders-to-erp"
        },
        attrs
      )
    )
  end

  test "raising tells the people with a part, numbers the alert and records its timeline", ctx do
    {:ok, sam} = People.create(ctx.tenant.id, ctx.admin, %{name: "Sam Cole"})
    {:ok, mia} = People.create(ctx.tenant.id, ctx.admin, %{name: "Mia Ross"})

    {:ok, ann} =
      People.create(ctx.tenant.id, ctx.admin, %{name: "Ann Reed", mail_alert_told: :off})

    {:ok, _} = People.set_part(sam, ctx.erp, ctx.admin, :decides)
    {:ok, _} = People.set_part(mia, ctx.erp, ctx.admin, :looks_after)
    {:ok, _} = People.set_part(ann, ctx.erp, ctx.admin, :is_told)

    assert {:ok, alert, :new} = raise_one(ctx)
    assert alert.number == 1
    assert alert.state == :open
    assert alert.key == "Orders are not reaching the ERP"
    assert alert.told |> Enum.map(& &1["name"]) |> Enum.sort() == ["Mia Ross", "Sam Cole"]

    {:ok, alert} = Book.get(ctx.tenant.id, ctx.admin, "ALR-1")
    # The second :told is Alerts.Mail on the two without a login.
    assert [:raised, :told | _] = Enum.map(alert.events, & &1.kind)
    assert hd(alert.events).text =~ "orders-to-erp raised this alert"
    assert Book.unattended_count(ctx.tenant.id) == 1
  end

  test "the same sentence while it is open is the same alert; after it ends it is a new one",
       ctx do
    {:ok, first, :new} = raise_one(ctx)
    assert {:ok, again, :again} = raise_one(ctx, %{"summary" => "Still refused"})
    assert again.id == first.id
    assert again.summary == "Still refused"

    {:ok, [_one]} = Book.list(ctx.tenant.id, ctx.admin)

    {:ok, ended} =
      Book.end_by_key(ctx.tenant.id, [About.system(ctx.erp)], first.key, "Closed by its pipeline")

    assert ended.state == :over
    assert ended.ended_at

    assert {:ok, nil} =
             Book.end_by_key(ctx.tenant.id, [About.system(ctx.erp)], first.key, "nothing open")

    {:ok, second, :new} = raise_one(ctx)
    assert second.number == 2
    assert {:ok, [before]} = Book.before(second, ctx.admin)
    assert before.id == first.id

    assert {:ok, [_open]} = Book.list(ctx.tenant.id, ctx.admin, state: :open)

    assert {:ok, [_over]} =
             Book.list(ctx.tenant.id, ctx.admin, state: :over, system_id: ctx.erp.id)
  end

  test "taking, quiet, closing by hand and opening again", ctx do
    {:ok, alert, :new} = raise_one(ctx)

    {:ok, alert} = Book.take(alert, ctx.admin, ctx.admin)
    assert alert.holder_id == ctx.admin.id
    assert Book.unattended_count(ctx.tenant.id) == 0

    {:ok, alert} = Book.quiet(alert, ctx.admin, 60)
    assert DateTime.compare(alert.quiet_until, DateTime.utc_now()) == :gt

    {:ok, alert} = Book.end_alert(alert, ctx.admin, "Closed by hand: restarted")
    assert alert.ended_how == "Closed by hand: restarted"

    {:ok, alert} = Book.reopen(alert, ctx.admin)
    assert alert.state == :open
    assert is_nil(alert.quiet_until)
    assert is_nil(alert.ended_how)

    {:ok, alert} = Book.get(ctx.tenant.id, ctx.admin, alert.id)

    assert Enum.map(alert.events, & &1.kind) == [:raised, :taken, :quiet, :over, :reopened]

    assert Enum.find(alert.events, &(&1.kind == :quiet)).text =~
             MemberName.shown(ctx.admin)
  end

  test "an unknown alert is not found, by number or by id", ctx do
    assert {:error, :not_found} = Book.get(ctx.tenant.id, ctx.admin, "ALR-99")
    assert {:error, :not_found} = Book.get(ctx.tenant.id, ctx.admin, Ecto.UUID.generate())
  end

  test "a member of another tenant does not see the alerts", ctx do
    {:ok, _alert, :new} = raise_one(ctx)
    other = create_tenant()
    stranger = create_user(%{current_tenant_id: other.id})
    assert {:ok, []} = Book.list(ctx.tenant.id, stranger)
  end

  test "a window lists the alerts opened in it; the open ones are counted", ctx do
    {:ok, alert, :new} = raise_one(ctx)
    now = DateTime.utc_now()
    hour_ago = DateTime.add(now, -3600, :second)

    assert {:ok, [_]} = Book.list(ctx.tenant.id, ctx.admin, from: hour_ago, to: now)
    assert {:ok, [_]} = Book.list(ctx.tenant.id, ctx.admin, from: hour_ago)
    assert {:ok, []} = Book.list(ctx.tenant.id, ctx.admin, to: hour_ago)
    assert {:ok, 1} = Book.open_count(ctx.tenant.id, ctx.admin)

    {:ok, _} = Book.end_alert(alert, ctx.admin, "Closed by hand")
    assert {:ok, 0} = Book.open_count(ctx.tenant.id, ctx.admin)
  end
end
