defmodule Alternera.Conversations.MailLimitsTest do
  @moduledoc """
  The hourly mail limits' own arithmetic: a limit is reached, a refusal
  counts nothing, a count given back is free again, and an hour later it is
  gone.
  """

  use Alternera.DataCase, async: true

  alias Alternera.Conversations.{MailCount, MailLimits}
  alias Alternera.SystemActor

  defp unique, do: "#{System.unique_integer([:positive])}@example.com"

  test "a refusal names the limit and counts nothing" do
    {member, address} = {unique(), unique()}
    take = &MailLimits.take(copies_by_member: member, copies_to_address: &1)

    taken = for _ <- 1..5, do: elem({:ok, _} = take.(address), 1)
    assert {:error, :copies_to_address} = take.(String.upcase(address))

    # The member still has 15 of 20: the refused one was given back.
    for _ <- 1..15, do: assert({:ok, _} = take.(unique()))
    assert {:error, :copies_by_member} = take.(unique())

    :ok = MailLimits.give_back(hd(taken))
    assert {:ok, _} = take.(address)
  end

  test "a count is over after an hour, and pruned" do
    address = unique()
    for _ <- 1..5, do: {:ok, _} = MailLimits.take(copies_to_address: address)
    assert {:error, :copies_to_address} = MailLimits.take(copies_to_address: address)

    old = DateTime.add(DateTime.utc_now(), -3601, :second)
    rows = Ash.read!(MailCount, actor: SystemActor.new())
    for row <- rows, do: Ash.Seed.update!(row, %{inserted_at: old})

    assert {:ok, [fresh]} = MailLimits.take(copies_to_address: address)
    :ok = MailLimits.prune()
    assert [%{id: id}] = Ash.read!(MailCount, actor: SystemActor.new())
    assert id == fresh.id
  end

  test "nobody but the system reads or writes a count" do
    {:ok, _} = MailLimits.take(copies_to_address: unique())
    user = Alternera.TestHelpers.create_user()
    assert {:error, %Ash.Error.Forbidden{}} = Ash.create(MailCount, %{key: "x"}, actor: user)
    refute match?({:ok, [_ | _]}, Ash.read(MailCount, actor: user))
  end
end
