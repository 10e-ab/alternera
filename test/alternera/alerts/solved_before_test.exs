defmodule Alternera.Alerts.SolvedBeforeTest do
  @moduledoc """
  Solved before (plan 072 phase 7): entries numbered per tenant, written
  as drafts or published; the assistant's new drafts and additions, taken
  or left and published; the entries an alert shows (linked by its key on
  its system first, then by words); and what a use records.
  """

  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Alerts.{About, Book, SolvedBefore}
  alias Alternera.Landscape.Systems
  alias Alternera.SystemActor

  setup do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    {:ok, erp} = Systems.create(tenant.id, admin, %{key: "erp", name: "ERP"})
    {:ok, shop} = Systems.create(tenant.id, admin, %{key: "shop", name: "Web shop"})

    {:ok, alert, :new} =
      Book.raise_alert(erp.tenant_id, [About.system(erp)], SystemActor.new(), %{
        "title" => "Orders are not reaching the ERP",
        "summary" => "Every call refused",
        "raised_by_kind" => :pipeline
      })

    %{tenant: tenant, admin: admin, erp: erp, shop: shop, alert: alert}
  end

  defp write(ctx, attrs) do
    SolvedBefore.write(
      ctx.tenant.id,
      ctx.admin,
      Map.merge(%{state: :published, system_id: ctx.erp.id}, attrs)
    )
  end

  test "an entry written by hand is numbered and published; one saved is a draft", ctx do
    {:ok, one} = write(ctx, %{title: "The ERP refuses every call", todo: "Check\nWrite"})
    assert one.number == 1
    assert one.state == :published
    assert one.checked_by_id == ctx.admin.id
    assert SolvedBefore.label(one) == "KB-1"

    {:ok, two} = write(ctx, %{title: "Untitled", state: nil})
    assert two.number == 2
    assert two.state == :draft

    assert {:ok, %{id: id}} = SolvedBefore.get(ctx.tenant.id, ctx.admin, "KB-1")
    assert id == one.id
    assert {:error, :not_found} = SolvedBefore.get(ctx.tenant.id, ctx.admin, "KB-9")

    assert {:ok, [found]} = SolvedBefore.list(ctx.tenant.id, ctx.admin, query: "refuses erp")
    assert found.id == one.id
    assert {:ok, []} = SolvedBefore.list(ctx.tenant.id, ctx.admin, query: "price list")
  end

  test "the assistant's additions are taken or left, and the last one checks the entry", ctx do
    {:ok, entry} = write(ctx, %{title: "The ERP refuses every call", todo: "Check every flow"})

    {:ok, entry} =
      SolvedBefore.draft(ctx.tenant.id, SystemActor.new(), %{
        entry: entry,
        from_alert_id: ctx.alert.id,
        additions: [
          %{"section" => "todo", "text" => "Tell the order desk"},
          %{section: "why", text: "A late upgrade"}
        ]
      })

    assert length(entry.additions) == 2
    [todo, why] = entry.additions

    {:ok, entry} = SolvedBefore.take_addition(entry, ctx.admin, todo["id"])
    assert entry.todo == "Check every flow\nTell the order desk"

    {:ok, entry} = SolvedBefore.leave_addition(entry, ctx.admin, why["id"])
    assert entry.additions == []
    assert is_nil(entry.why)
    assert List.last(entry.history)["how"] == "Drafted, then checked"
  end

  test "a drafted new entry is published after a check, or discarded", ctx do
    {:ok, draft} =
      SolvedBefore.draft(ctx.tenant.id, SystemActor.new(), %{
        title: "The ERP is slow on Sundays",
        system_id: ctx.erp.id
      })

    assert draft.drafted
    assert draft.state == :draft

    {:ok, published} = SolvedBefore.publish(draft, ctx.admin)
    assert published.state == :published
    assert published.checked_at

    {:ok, other} = SolvedBefore.draft(ctx.tenant.id, SystemActor.new(), %{title: "Throwaway"})
    assert {:ok, :deleted} = SolvedBefore.discard(other, ctx.admin)
    assert {:error, :not_found} = SolvedBefore.get(ctx.tenant.id, ctx.admin, other.id)
  end

  test "an alert shows its linked entries first, then close ones by words; drafts never", ctx do
    {:ok, linked} = write(ctx, %{title: "The ERP refuses every call", shows_on: [ctx.alert.key]})

    {:ok, close} =
      write(ctx, %{
        title: "Orders refused by the shop",
        system_id: ctx.shop.id,
        summary: "Every order call refused"
      })

    {:ok, _unrelated} = write(ctx, %{title: "Price list missing"})

    {:ok, _draft} =
      SolvedBefore.draft(ctx.tenant.id, SystemActor.new(), %{
        title: "Orders refused every call",
        system_id: ctx.erp.id,
        shows_on: [ctx.alert.key]
      })

    assert {[%{id: linked_id}], [%{id: close_id}]} = SolvedBefore.for_alert(ctx.alert, ctx.admin)
    assert linked_id == linked.id
    assert close_id == close.id
  end

  test "a use is recorded once per alert, and an entry that helped starts showing on its key",
       ctx do
    {:ok, entry} = write(ctx, %{title: "The ERP refuses every call"})
    {:ok, entry} = SolvedBefore.record_use(entry, ctx.admin, ctx.alert, false)
    assert SolvedBefore.worked(entry) == {1, 0}
    assert entry.shows_on == []

    {:ok, entry} = SolvedBefore.record_use(entry, ctx.admin, ctx.alert, true)
    assert SolvedBefore.worked(entry) == {1, 1}
    assert entry.shows_on == [ctx.alert.key]

    {:ok, alert} = Book.get(ctx.tenant.id, ctx.admin, ctx.alert.id)
    assert Enum.any?(alert.events, &(&1.kind == :note and &1.text =~ "KB-1 helped"))
  end

  test "the typical time until over with an entry and without", ctx do
    {:ok, entry} = write(ctx, %{title: "The ERP refuses every call"})
    {:ok, entry} = SolvedBefore.record_use(entry, ctx.admin, ctx.alert, true)
    {:ok, ended} = Book.end_alert(ctx.alert, ctx.admin, "Closed by hand: restarted")

    {:ok, other, :new} =
      Book.raise_alert(ctx.shop.tenant_id, [About.system(ctx.shop)], SystemActor.new(), %{
        "title" => "Slow",
        "raised_by_kind" => :watch
      })

    {:ok, other} = Book.end_alert(other, ctx.admin, "over")

    assert {with, without} = SolvedBefore.typical_until_over([ended, other], [entry])
    assert is_integer(with)
    assert is_integer(without)
    assert {nil, nil} = SolvedBefore.typical_until_over([], [])
  end
end
