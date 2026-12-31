defmodule Alternera.Testing.Simulator.LinksTest do
  @moduledoc """
  What a run's requests hand on to later ones (`Simulator.Links`), by the
  table alone: no run, no proxy.
  """
  use ExUnit.Case, async: true

  alias Alternera.Testing.Simulator.Links

  setup do
    Links.create_table()
    run = Ecto.UUID.generate()
    on_exit(fn -> Links.drop(run) end)
    %{run: run}
  end

  describe "values" do
    test "a copy recalls what the same copy remembered", %{run: run} do
      :ok = Links.remember(run, "0.2", "create", "order", 100, 777)

      assert Links.recall(run, "0.2", "order", "100", 50) == {:ok, 777}
      assert Links.recall(run, "0.2", "order", 100, 50) == {:ok, 777}
      assert Links.recall(run, "0.2", "invoice", 100, 50) == :none
      assert Links.recall(Ecto.UUID.generate(), "0.2", "order", 100, 50) == :none
    end

    test "a copy the earlier request has no like of falls back on the first of its pass",
         %{run: run} do
      :ok = Links.remember(run, "1.0", "create", "order", 100, 801)

      assert Links.recall(run, "1.7", "order", 100, 50) == {:ok, 801}
      # Another pass through the window makes its own.
      assert Links.recall(run, "0.7", "order", 100, 50) == :none
    end

    test "a request that made no value fails the copy that recalls it", %{run: run} do
      :ok = Links.remember(run, "0.1", "create", "order", 100, nil)

      assert Links.recall(run, "0.1", "order", 100, 50) == :failed
    end

    test "a value over the limit is refused, and so is a run's fill", %{run: run} do
      large = String.duplicate("x", 70_000)

      assert Links.remember(run, "0.0", "create", "body", 1, large) ==
               {:error, :store_value_too_large}

      assert Links.recall(run, "0.0", "body", 1, 50) == :none

      value = String.duplicate("x", 60_000)

      results =
        for n <- 1..1_200, do: Links.remember(run, "0.0", "create", "body", n, value)

      assert :ok in results
      assert List.last(results) == {:error, :store_full}
      # A refused value takes no room: a small one still fits.
      assert Links.remember(run, "0.0", "create", "order", 100, 777) == :ok
    end

    test "a value written again takes the room of the new one only", %{run: run} do
      value = String.duplicate("x", 60_000)

      # Twice the run's limit, under one name and recorded value.
      results = for _n <- 1..2_400, do: Links.remember(run, "0.0", "create", "body", 1, value)

      assert Enum.uniq(results) == [:ok]
      assert Links.recall(run, "0.0", "body", 1, 50) == {:ok, value}
    end
  end

  describe "what became of the request that makes a value" do
    # The create's After was run on its recorded answer: it makes order 100.
    setup %{run: run} do
      assert Links.claim(run, "create")
      refute Links.claim(run, "create")
      :ok = Links.declare(run, "create", "order", 100)
      :ok = Links.declared(run, "create")
      :ok
    end

    test "on its way: wait. Over with a value: the value", %{run: run} do
      :ok = Links.expect(run, [{"create", "0.0", 10}])
      assert Links.recall(run, "0.0", "order", 100, 50) == :wait
      # Another copy's create is not this copy's.
      assert Links.recall(run, "1.0", "order", 100, 50) == :none

      :ok = Links.remember(run, "0.0", "create", "order", 100, 777)
      :ok = Links.finish(run, "0.0", "create", true)
      assert Links.recall(run, "0.0", "order", 100, 50) == {:ok, 777}
    end

    test "failed without an answer: failed, though it remembered nothing", %{run: run} do
      :ok = Links.expect(run, [{"create", "0.0", 10}])
      :ok = Links.finish(run, "0.0", "create", false)

      assert Links.recall(run, "0.0", "order", 100, 50) == :failed
    end

    test "word that it is coming, after word that it failed, changes nothing", %{run: run} do
      :ok = Links.finish(run, "0.0", "create", false)
      :ok = Links.expect(run, [{"create", "0.0", 10}, {"create", "0.1", 20}])

      assert Links.recall(run, "0.0", "order", 100, 50) == :failed
      assert Links.recall(run, "0.1", "order", 100, 50) == :wait
    end

    test "a copy the create has no like of follows the pass's first", %{run: run} do
      :ok = Links.expect(run, [{"create", "0.0", 10}])
      assert Links.recall(run, "0.4", "order", 100, 50) == :wait

      :ok = Links.finish(run, "0.0", "create", false)
      assert Links.recall(run, "0.4", "order", 100, 50) == :failed
    end

    test "a value nobody makes does not wait for the requests on their way", %{run: run} do
      :ok = Links.expect(run, [{"create", "0.0", 10}])

      assert Links.recall(run, "0.0", "order", 55, 50) == :none
    end
  end

  describe "a request that has not said what it makes" do
    test "holds the later requests of its copy, and no others", %{run: run} do
      :ok = Links.expect(run, [{"create", "0.0", 10}])

      assert Links.recall(run, "0.0", "order", 100, 50) == :wait
      # One that is due before it, and another copy's.
      assert Links.recall(run, "0.0", "order", 100, 5) == :none
      assert Links.recall(run, "0.1", "order", 100, 50) == :none

      Links.claim(run, "create")
      assert Links.recall(run, "0.0", "order", 100, 50) == :wait
      :ok = Links.declared(run, "create")
      assert Links.recall(run, "0.0", "order", 100, 50) == :none
    end
  end

  describe "the place a script names" do
    test "is read back, with the name and the recorded value", %{run: run} do
      place = Links.place(run, "0.3", "kept-row", 1_500, "run", "invoice")

      assert {:ok,
              %{
                run_id: ^run,
                row: "invoice",
                copy: "0.3",
                source: "kept-row",
                due: 1_500,
                mode: "run",
                name: "order"
              }, "100"} = Links.parse(Links.key(place, "order", 100))

      # A recorded value may hold the separator; a steady row has no kept row.
      assert {:ok, %{source: nil}, "a|b"} =
               Links.parse(Links.key(Links.place(run, "0.0", nil, 0, "nowait"), "order", "a|b"))
    end

    test "is refused when this node did not sign it", %{run: run} do
      place = Links.place(run, "0.3", "kept-row", 1_500, "run")
      other = String.replace(place, "0.3", "0.4")

      assert Links.parse(Links.key(other, "order", 100)) == :error
      assert Links.parse("#{run}|0.0||0|run|||order|100") == :error
      assert Links.parse("order") == :error
      assert Links.parse(nil) == :error
    end
  end

  describe "a request that recalls" do
    defp asking(run, mode \\ "run") do
      {:ok, place, recorded} =
        Links.parse(Links.key(Links.place(run, "0.0", "read", 50, mode), "order", 100))

      {place, recorded}
    end

    test "waits for what it asked for, and no longer", %{run: run} do
      Links.claim(run, "create")
      Links.declare(run, "create", "order", 100)
      Links.declared(run, "create")
      Links.expect(run, [{"create", "0.0", 10}])

      {place, recorded} = asking(run)
      assert Links.recall_at(place, recorded) == :wait
      test = self()
      spawn_link(fn -> send(test, {:waited, Links.wait(run, "read", "0.0", 5_000)}) end)

      refute_receive {:waited, _result}, 150
      Links.finish(run, "0.0", "create", true)
      assert_receive {:waited, :ok}, 1_000

      # Nothing noted: nothing to wait for.
      assert Links.wait(run, "read", "0.0", 5_000) == :ok
    end

    test "gives up, and then goes without", %{run: run} do
      Links.expect(run, [{"create", "0.0", 10}])

      {place, recorded} = asking(run)
      assert Links.recall_at(place, recorded) == :wait
      assert Links.wait(run, "read", "0.0", 60) == :timeout

      {place, recorded} = asking(run, "nowait")
      assert Links.recall_at(place, recorded) == :none
    end

    test "finds nothing while its pipeline only says what it makes", %{run: run} do
      Links.remember(run, "0.0", "create", "order", 100, 777)

      {place, recorded} = asking(run, "declare")
      assert Links.recall_at(place, recorded) == :none
    end
  end

  test "a run's entries go with it", %{run: run} do
    Links.remember(run, "0.0", "create", "order", 100, 777)
    Links.expect(run, [{"create", "0.0", 1}])
    assert Links.held(run) == 4

    Links.drop(run)
    assert Links.held(run) == 0
    assert Links.recall(run, "0.0", "order", 100, 50) == :none
  end

  describe "the limit on what a run holds" do
    test "a name or a recorded value of any length is no key", %{run: run} do
      place = Links.place(run, "0.0", "create", 5, "declare")

      assert {:ok, _place, _recorded} = Links.parse(Links.key(place, "order", 100))
      assert Links.parse(Links.key(place, String.duplicate("n", 1_000), 100)) == :error
      assert Links.parse(Links.key(place, "order", String.duplicate("r", 100_000))) == :error
    end

    test "what a request says it makes counts", %{run: run} do
      recorded = String.duplicate("r", 8_000)

      results =
        for n <- 1..9_000, do: Links.declare(run, "create", "n#{n}", recorded)

      assert hd(results) == :ok
      assert List.last(results) == {:error, :store_full}
      # Said again it takes no more room, and is still taken.
      assert Links.declare(run, "create", "n1", recorded) == :ok
      assert Links.held(run) < 9_000
    end

    test "writes of one value at once leave the count at what is held", %{run: run} do
      large = String.duplicate("x", 60_000)

      1..20
      |> Task.async_stream(
        fn _task ->
          for n <- 1..500 do
            value = if rem(n, 2) == 0, do: large, else: 1
            Links.remember(run, "0.0", nil, "order", 1, value)
          end
        end,
        timeout: 60_000
      )
      |> Stream.run()

      :ok = Links.remember(run, "0.0", nil, "order", 1, 1)
      [{_key, _kept, size}] = :ets.lookup(:simulator_links, {run, :value, "0.0", "order", "1"})
      assert :ets.lookup_element(:simulator_links, {run, :bytes}, 2) == size
    end
  end
end
