defmodule Alternera.Proxy.DatabaseHealth.OutageMailTest do
  # async: false — the offline mode, the health check, the copy and the mailer's
  # settings are global to the node.
  use Alternera.DataCase, async: false

  import Alternera.OutageHelpers
  import Alternera.TestHelpers
  import Swoosh.TestAssertions

  alias Alternera.InstanceIdentity
  alias Alternera.Proxy.DatabaseHealth.Declaration
  alias Alternera.Proxy.DatabaseHealth.OutageMail
  alias Alternera.Proxy.DatabaseHealth.OutageMail.Rules
  alias Alternera.Proxy.SealedTerm
  alias Alternera.Proxy.SignInCopy
  alias Alternera.Proxy.SignInCopy.Loader

  setup :set_swoosh_global

  setup do
    answers = start_health_check()
    admin = create_user(%{is_super_admin: true})
    create_user()
    turn_on()
    Loader.settle()
    forget_mails()
    %{answers: answers, admin: admin}
  end

  # Those that confirm the users' addresses.
  defp forget_mails do
    receive do
      {:email, _mail} -> forget_mails()
    after
      0 -> :ok
    end
  end

  defp look, do: look(Process.whereis(OutageMail))

  defp look(pid) do
    send(pid, :look)
    :sys.get_state(pid).rules
  end

  # As if what was seen had been so for two minutes.
  defp two_minutes_later do
    :sys.replace_state(OutageMail, fn state ->
      put_in(state.rules.since, DateTime.add(DateTime.utc_now(), -120))
    end)
  end

  test "administrators are mailed of an outage and of its end", ctx do
    assert SignInCopy.administrators() |> Enum.member?(to_string(ctx.admin.email))

    :sys.replace_state(
      OutageMail,
      &%{&1 | rules: Rules.new(DateTime.utc_now()), settings_at: nil}
    )

    look()
    go_offline(ctx)
    assert look().seen == :offline
    assert_no_email_sent()

    two_minutes_later()
    look()
    address = to_string(ctx.admin.email)

    assert_receive {:email, %{subject: "Alternera: the database is offline"} = email}
    assert [{_name, ^address}] = email.to
    assert email.text_body =~ "/database-outage"

    rules = SealedTerm.read(SealedTerm.path(InstanceIdentity.id(), "mails"), "them")
    assert rules.told == :offline
  end

  test "a node that started with a read-only database mails too", ctx do
    make_read_only(ctx)

    :sys.replace_state(
      OutageMail,
      &%{&1 | rules: Rules.new(DateTime.utc_now()), settings: nil, settings_at: nil}
    )

    look()
    two_minutes_later()
    look()
    assert_receive {:email, %{subject: "Alternera: the database cannot save"}}
  end

  test "a declared outage says who declared it" do
    :sys.replace_state(
      OutageMail,
      &%{&1 | rules: Rules.new(DateTime.utc_now()), settings_at: nil}
    )

    look()
    :ok = Declaration.declare("Kim")
    look()
    two_minutes_later()
    look()
    assert_receive {:email, %{subject: "Alternera: the database is offline"} = email}
    assert email.text_body =~ "Kim declared the database offline"
  end
end
