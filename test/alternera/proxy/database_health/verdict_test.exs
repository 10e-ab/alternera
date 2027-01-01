defmodule Alternera.Proxy.DatabaseHealth.VerdictTest do
  use ExUnit.Case, async: true

  alias Alternera.Proxy.DatabaseHealth.Verdict

  # Rounds two seconds apart, from 100 s on; a recording was last saved long
  # before unless a round says otherwise.
  defp rounds(verdict, results, from \\ 100_000) do
    results
    |> Enum.with_index()
    |> Enum.reduce(verdict, fn {result, n}, verdict ->
      round =
        Map.merge(
          %{write: :not_asked, trial: :not_asked, last_ok: 0, at: from + n * 2_000},
          result
        )

      Verdict.checked(verdict, round)
    end)
  end

  @no_answer %{probe: {:error, "refused"}}
  @answers %{probe: :writable}
  @saves %{probe: :writable, write: :ok}
  @full %{probe: :writable, write: {:error, "no space left on device"}}

  test "three failures in a row are offline, two are not" do
    online = Verdict.new(false)
    assert rounds(online, [@no_answer, @no_answer]).state == :online

    assert rounds(online, [@no_answer, @no_answer, @answers, @no_answer, @no_answer]).state ==
             :online

    offline = rounds(online, [@no_answer, @no_answer, @no_answer])
    assert %{state: :offline, reason: "refused", since: %DateTime{}} = offline
  end

  test "one check without an answer is enough to read elsewhere, whatever was just saved" do
    online = Verdict.new(false)
    assert Verdict.readable?(online)
    refute Verdict.readable?(rounds(online, [Map.put(@no_answer, :last_ok, 99_900)]))
    assert Verdict.readable?(rounds(online, [@no_answer, @answers]))
    assert Verdict.readable?(rounds(online, [@full, @full, @full]))

    offline = rounds(online, [@no_answer, @no_answer, @no_answer])
    refute Verdict.readable?(rounds(offline, [@answers]))
    assert Verdict.readable?(rounds(offline, [@answers, @answers, @answers]))
  end

  test "a recording that was saved just now outweighs the probe" do
    saved = Map.put(@no_answer, :last_ok, 103_900)
    assert rounds(Verdict.new(false), [@no_answer, @no_answer, saved]).state == :online
  end

  test "the pool is asked when it may be the probe alone that fails" do
    online = Verdict.new(false)
    assert Verdict.ask_pool?(online, 99_000, 100_000)
    refute Verdict.ask_pool?(online, 90_000, 100_000)
    assert Verdict.ask_pool?(rounds(online, [@no_answer, @no_answer]), 90_000, 100_000)
    assert Verdict.ask_pool?(Verdict.new(true), 90_000, 100_000)
  end

  test "three writes the server fails are cannot save, when it answers" do
    assert rounds(Verdict.new(false), [@full, @full]).state == :online
    assert rounds(Verdict.new(false), [@full, @full, @full]).state == :cannot_save
    standby = %{probe: :standby}
    assert rounds(Verdict.new(false), [standby, standby, standby]).state == :cannot_save
  end

  test "a success between failed recordings begins the count again" do
    failed = fn verdict, last_ok, now ->
      Verdict.write_failed(verdict, "disk full", last_ok, now)
    end

    online = Verdict.new(false)

    assert online |> failed.(0, 10) |> failed.(0, 20) |> failed.(0, 30) |> Map.get(:state) ==
             :cannot_save

    assert online |> failed.(0, 10) |> failed.(0, 20) |> failed.(25, 30) |> Map.get(:state) ==
             :online
  end

  test "failed writes while the probe fails too are offline" do
    verdict = rounds(Verdict.new(false), [@no_answer])
    verdict = Enum.reduce(1..3, verdict, &Verdict.write_failed(&2, "closed", 0, 102_000 + &1))
    assert verdict.state == :offline
  end

  test "back after three answers, three saved heartbeats and a trial batch" do
    down = Verdict.new(true)
    round = %{probe: :writable, write: :ok, at: 0}
    refute Verdict.trial_due?(down, round)
    verdict = rounds(down, [@saves, @saves])
    assert verdict.state == :offline
    assert Verdict.trial_due?(verdict, round)
    refute Verdict.trial_due?(verdict, %{round | write: {:error, "full"}})

    assert rounds(verdict, [Map.put(@saves, :trial, :ok)]) ==
             %Verdict{state: :online, answers: 3}
  end

  test "it answers and does not save: cannot save, with the time the outage began" do
    offline = Verdict.new(true)
    verdict = rounds(offline, [@full, @full, @full])
    assert verdict.state == :cannot_save
    assert verdict.since == offline.since
  end

  test "a failed trial waits longer and tries less, up to five minutes" do
    verdict = rounds(Verdict.new(true), [@saves, @saves])
    failed = Map.put(@saves, :trial, {:error, %RuntimeError{message: "full"}})

    verdict = rounds(verdict, [failed])

    assert %{state: :cannot_save, trial_rows: 100, next_trial: 110_000, trial_wait: 20_000} =
             verdict

    refute Verdict.trial_due?(verdict, %{probe: :writable, write: :ok, at: 109_999})
    assert Verdict.trial_due?(verdict, %{probe: :writable, write: :ok, at: 110_000})

    verdict = rounds(verdict, List.duplicate(failed, 12))
    assert %{trial_rows: 10, trial_wait: 300_000} = verdict
  end

  test "a wait for a connection that ran out is a slow database" do
    assert Verdict.slow?(%DBConnection.ConnectionError{message: "", reason: :queue_timeout})
    refute Verdict.slow?(%DBConnection.ConnectionError{message: "closed", reason: :error})
  end
end
