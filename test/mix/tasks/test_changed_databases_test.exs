defmodule Mix.Tasks.Test.Changed.DatabasesTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias Mix.Tasks.Test.Changed.Databases

  # A base no real run uses. Each claim opens its own database session, as a
  # run in another checkout does.
  setup do
    suffix = Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    %{base: "_claim_#{suffix}_"}
  end

  defp claim(base, fun \\ & &1) do
    {result, shown} = with_io(fn -> Databases.with_free_base(base, 2, fun) end)
    {result, shown}
  end

  test "a free base is used as it is, and is free again afterwards", %{base: base} do
    assert claim(base) == {base, ""}
    assert claim(base) == {base, ""}
  end

  test "runs at the same time each get databases of their own", %{base: base} do
    {{second, third, shown}, _} =
      claim(base, fn ^base ->
        {{second, third}, shown} =
          claim(base, fn second ->
            {third, _} = claim(base)
            {second, third}
          end)

        {second, third, shown}
      end)

    assert {second, third} == {"#{base}_run2_", "#{base}_run3_"}

    assert shown =~
             "alternera_test#{base}1 to alternera_test#{base}2 are in use by another run; " <>
               "this one uses alternera_test#{base}_run2_1 to alternera_test#{base}_run2_2"
  end

  test "a run that raises or is killed releases its base", %{base: base} do
    assert_raise RuntimeError, fn -> claim(base, fn _ -> raise "stopped" end) end
    assert {^base, _} = claim(base)

    parent = self()

    {pid, monitor} =
      spawn_monitor(fn ->
        Databases.with_free_base(base, 2, fn _ ->
          send(parent, :claimed)
          Process.sleep(:infinity)
        end)
      end)

    assert_receive :claimed, 5_000
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
    assert eventually_free?(base)
  end

  # A checkout that takes no lock, or what a killed run left running.
  test "a base with a client on one of its databases is taken", %{base: base} do
    # The suite is connected to its own database all along.
    connected = Alternera.Repo.config()[:database]

    name = fn
      ^base, 2 -> connected
      other, i -> "alternera_test#{other}#{i}"
    end

    with_io(fn ->
      assert Databases.with_free_base(base, 2, & &1, name) == "#{base}_run2_"
    end)
  end

  test "when every set is taken, the run stops and says so", %{base: base} do
    error =
      assert_raise Mix.Error, fn ->
        hold = fn hold, depth ->
          claim(base, fn _ -> if depth < 6, do: hold.(hold, depth + 1) end)
        end

        hold.(hold, 1)
      end

    assert error.message =~ "all 5 sets of test databases"
    assert error.message =~ "MIX_TEST_PARTITION"
  end

  # Postgres ends a session a moment after its socket closes.
  defp eventually_free?(base, tries \\ 100) do
    cond do
      match?({^base, _}, claim(base)) -> true
      tries == 0 -> false
      true -> Process.sleep(50) && eventually_free?(base, tries - 1)
    end
  end
end
