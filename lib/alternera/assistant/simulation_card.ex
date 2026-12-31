defmodule Alternera.Assistant.SimulationCard do
  @moduledoc """
  What the permission card of `start_simulation` shows
  (`Assistant.ConversationServer`): how much the run sends, for how long, and
  what answers it, read when the card opens. The call names the simulation
  alone, which says nothing of the load to who is asked.
  """

  alias Alternera.Assistant.PermissionCard
  alias Alternera.RecordRef
  alias Alternera.SystemActor
  alias Alternera.Testing.Simulation
  alias Alternera.Testing.Simulation.Rows
  alias Alternera.Testing.Simulator.Plan

  require Logger

  @doc """
  `{title, target, change}` for a card over `args`, the arguments of
  `start_simulation`, in `tenant_id`; nil when they name no simulation there
  is (the tool refuses it).
  """
  @spec details(String.t(), map()) :: {String.t(), String.t() | nil, map() | nil} | nil
  def details(tenant_id, %{"simulation" => "" <> _ = value}) do
    with {:ok, simulations} <- Simulation.list(actor: SystemActor.new(), tenant: tenant_id),
         {:ok, simulation} <- RecordRef.pick(simulations, value, "simulation") do
      {PermissionCard.visible("Start the simulation #{simulation.name}"),
       PermissionCard.visible(sends(simulation)),
       %{content: simulation |> answered() |> Enum.join("\n") |> PermissionCard.visible()}}
    else
      {:error, {_reason, _message}} ->
        nil

      {:error, error} ->
        Logger.error("The simulations of #{tenant_id} were not read: #{inspect(error)}")
        nil
    end
  end

  def details(_tenant_id, _args), do: nil

  defp sends(simulation) do
    seconds = Plan.length_s(simulation)
    a_second = simulation.send_rows |> Enum.map(&Rows.per_second/1) |> Enum.sum()

    saved =
      if a_second > 0,
        do: "#{rate(a_second)} for #{length_words(seconds)}, #{count(round(a_second * seconds))}"

    [saved, window(simulation, seconds)]
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> "nothing is set to be sent"
      parts -> Enum.join(parts, ", and ")
    end
  end

  defp window(simulation, seconds) do
    if Plan.played?(simulation) do
      requests = (simulation.recording["requests"] || 0) * simulation.repeat

      "the recorded window, #{count(requests)} before each Volume, in #{length_words(seconds)}"
    end
  end

  defp rate(a_second) when a_second >= 1, do: "#{number(a_second)} a second"
  defp rate(a_second), do: "#{number(a_second * 60)} a minute"

  defp number(value) do
    rounded = Float.round(value * 1.0, 1)
    if rounded == trunc(rounded), do: trunc(rounded), else: rounded
  end

  defp count(1), do: "1 request"
  defp count(n), do: "#{n} requests"

  defp length_words(seconds) when seconds < 60, do: words(seconds, "second")
  defp length_words(seconds) when rem(seconds, 60) == 0, do: words(div(seconds, 60), "minute")

  defp length_words(seconds),
    do: "#{words(div(seconds, 60), "minute")} #{words(rem(seconds, 60), "second")}"

  defp words(1, unit), do: "1 #{unit}"
  defp words(n, unit), do: "#{n} #{unit}s"

  # The real systems first: they are what a person has to look out for.
  defp answered(simulation) do
    real =
      for %{"answer" => "real"} = rule <- simulation.answer_rules do
        writes = if rule["allow_writes"], do: ", also what writes"
        "Real system: #{rule["host_pattern"] || "every allowed host"}#{writes}"
      end

    steps =
      case length(simulation.allowed_steps) do
        0 -> []
        1 -> ["1 pipeline step may reach outside in another way."]
        n -> ["#{n} pipeline steps may reach outside in another way."]
      end

    none =
      if real == [] and steps == [],
        do: ["No real system is called: mocks or recorded answers answer, or the call fails."],
        else: []

    real ++
      steps ++
      none ++ ["Stops by itself when #{simulation.stop_at_failed_percent}% of the requests fail."]
  end
end
