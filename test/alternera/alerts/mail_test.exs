defmodule Alternera.Alerts.MailTest do
  @moduledoc """
  Mail about an alert (plan 072 phase 8): the people told who have no login
  are mailed only when mail to people is licensed, the mail answers to the
  system's address, and each outcome is an event on the alert.
  """

  # async: false — the licensing test overrides are process-global.
  use Alternera.DataCase, async: false

  import Alternera.TestHelpers

  alias Alternera.Alerts.{About, Book, Mail}
  alias Alternera.Landscape.{People, Systems}
  alias Alternera.{Licensing, SystemActor, SystemSettings}

  setup do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    {:ok, erp} = Systems.create(tenant.id, admin, %{key: "erp", name: "ERP"})
    {:ok, sam} = People.create(tenant.id, admin, %{name: "Sam Cole", email: "sam@example.com"})
    {:ok, _} = People.set_part(sam, erp, admin, :looks_after)
    on_exit(fn -> Licensing.delete_test_override(:features) end)
    %{tenant: tenant, admin: admin, erp: erp, sam: sam}
  end

  defp raise_one(ctx) do
    {:ok, alert, :new} =
      Book.raise_alert(ctx.erp.tenant_id, [About.system(ctx.erp)], SystemActor.new(), %{
        "title" => "Orders are not reaching the ERP",
        "raised_by_kind" => :pipeline
      })

    {:ok, alert} = Book.get(ctx.tenant.id, ctx.admin, "ALR-#{alert.number}")
    Enum.map(alert.events, & &1.text)
  end

  test "without the licence nobody is mailed, and the alert says so", ctx do
    Licensing.put_test_override(:features, %{people_mail: false})
    texts = raise_one(ctx)
    assert Enum.any?(texts, &(&1 =~ "Not mailed to Sam Cole" and &1 =~ "licensing"))
  end

  test "with the licence the mail is tried and its outcome recorded", ctx do
    Licensing.put_test_override(:features, %{people_mail: true})
    texts = raise_one(ctx)

    assert Enum.any?(
             texts,
             &(&1 =~ "Mailed Sam Cole" or &1 =~ "The mail to Sam Cole could not be sent")
           )
  end

  test "an installation that sends no mail mails nobody, and the alert says so", ctx do
    Licensing.put_test_override(:features, %{people_mail: true})
    SystemSettings.put_test_override(:email, %{enabled: false, sender_address: nil})
    on_exit(fn -> SystemSettings.delete_test_override(:email) end)

    texts = raise_one(ctx)
    assert Enum.any?(texts, &(&1 =~ "Not mailed to Sam Cole" and &1 =~ "sends no mail"))
  end

  test "the mail names the alert and answers to the system's address", ctx do
    alert = %Alternera.Alerts.Alert{
      tenant_id: ctx.tenant.id,
      number: 7,
      title: "Orders stopped",
      summary: "The ERP refuses them.",
      closes_when: nil,
      about: [About.system(ctx.erp)]
    }

    item = Mail.item(alert, ctx.erp, :opened)
    assert item.subject == "Alert ALR-7 about ERP: Orders stopped"
    assert item.reply_to == "erp.#{ctx.tenant.slug}@mail.test"
    assert item.text =~ "goes to ERP's conversation"
    assert item.path == "/guest/systems/erp"

    over = Mail.item(%{alert | ended_how: "Closed by its pipeline"}, ctx.erp, :over)
    assert over.subject == "Over: alert ALR-7 about ERP: Orders stopped"
    assert over.text =~ "It is over: Closed by its pipeline"
  end
end
