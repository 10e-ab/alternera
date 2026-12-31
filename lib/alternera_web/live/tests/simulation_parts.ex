defmodule AlterneraWeb.Tests.SimulationParts do
  @moduledoc """
  What the simulator's screens share (the Simulations tab, a simulation's
  page and a run's): who may use them, their addresses, and how a run's
  outcome and its numbers are said.
  """

  use AlterneraWeb, :html

  require Logger

  alias Alternera.TenantFeatures
  alias AlterneraWeb.TestWriteAccess

  @turned_off "The simulator is turned off for this tenant."

  # -- who may ---------------------------------------------------------------

  @doc """
  Whether `user` may use the tenant's simulations now: the Simulator switch
  and the role that may replay (`AlterneraWeb.TestWriteAccess`). Asked again
  by every event, since either can change under an open page. A refusal is
  logged; `what` names the event ("start a simulation").
  """
  @spec check(term(), String.t() | nil, String.t()) :: :ok | {:error, String.t()}
  def check(user, tenant_id, what) do
    if is_binary(tenant_id) and TenantFeatures.on?(tenant_id, :simulator) do
      case TestWriteAccess.check(user, tenant_id) do
        :granted ->
          :ok

        access ->
          TestWriteAccess.log_refusal("Simulations: #{what}", user, tenant_id, access)
          {:error, TestWriteAccess.refusal_message(access, what)}
      end
    else
      Logger.warning("Refused to #{what} in tenant #{inspect(tenant_id)}: the simulator is off")
      {:error, @turned_off}
    end
  end

  # -- addresses -------------------------------------------------------------

  @doc "The Simulations tab. `query` keeps the tab's tenant (`%{\"tenant_id\" => id}` or `%{}`)."
  @spec list_path(map()) :: String.t()
  def list_path(query \\ %{}),
    do: with_query("/tests", Map.put(query, "tests_tab", "simulations"))

  @doc "A simulation's page; `\"new\"` for one not saved yet."
  @spec simulation_path(String.t(), map()) :: String.t()
  def simulation_path(id, query \\ %{}), do: with_query("/tests/simulations/#{id}", query)

  @doc "A section of a simulation's page: its `setup`, which is the page itself, or its `runs`."
  @spec section_path(String.t(), String.t(), map()) :: String.t()
  def section_path(id, "setup", query), do: simulation_path(id, query)

  def section_path(id, "runs", query),
    do: simulation_path(id, Map.put(query, "simulation_tab", "runs"))

  @doc "A run's page."
  @spec run_path(String.t(), String.t(), map()) :: String.t()
  def run_path(simulation_id, run_id, query \\ %{}),
    do: with_query("/tests/simulations/#{simulation_id}/runs/#{run_id}", query)

  defp with_query(path, query) when query == %{}, do: path
  defp with_query(path, query), do: path <> "?" <> URI.encode_query(query)

  # -- a run's outcome -------------------------------------------------------

  attr :id, :string, default: nil
  attr :status, :atom, required: true
  attr :stop_reason, :string, default: nil

  @doc "A run's outcome in words: sky for one that goes or went well, orange for one that failed."
  def run_pill(assigns) do
    ~H"""
    <.alternera_badge id={@id} color={status_colour(@status)}>
      {status_words(@status, @stop_reason)}
    </.alternera_badge>
    """
  end

  attr :id, :string, default: nil
  attr :status, :atom, required: true
  attr :totals, :map, required: true

  @doc """
  How many of a run's requests failed, beside `run_pill/1`, which says how it
  ended: one that finished may have failed throughout. Nothing for a run that
  sent nothing, or that goes and has not failed yet.
  """
  def outcome_pill(assigns) do
    assigns = assign(assigns, :outcome, outcome(assigns.status, assigns.totals || %{}))

    ~H"""
    <.alternera_badge :if={@outcome} id={@id} color={elem(@outcome, 1)}>
      {elem(@outcome, 0)}
    </.alternera_badge>
    """
  end

  @doc "The words and the colour of `outcome_pill/1`, or nil."
  @spec outcome(atom(), map()) :: {String.t(), String.t()} | nil
  def outcome(status, totals) do
    sent = totals["sent"] || 0
    failed = totals["failed"] || 0
    unsent = totals["failed_unsent"] || 0

    if failed > 0,
      do: {failed_words(sent, failed, unsent), "orange"},
      else: none_failed(status, sent)
  end

  defp failed_words(_sent, unsent, unsent), do: "#{number(unsent)} could not be sent"
  defp failed_words(sent, failed, unsent) when failed - unsent >= sent, do: "All failed"
  defp failed_words(_sent, failed, _unsent), do: "#{number(failed)} failed"

  defp none_failed(status, sent) when status == :running or sent == 0, do: nil
  defp none_failed(_ended, _sent), do: {"None failed", "sky"}

  @doc "The colour of `run_pill/1`."
  @spec status_colour(atom()) :: String.t()
  def status_colour(status) when status in [:running, :finished], do: "sky"
  def status_colour(:failing), do: "orange"
  def status_colour(_stopped_or_interrupted), do: "gray"

  @doc "The words of `run_pill/1`. A stopped run's reason says by whom."
  @spec status_words(atom(), String.t() | nil) :: String.t()
  def status_words(:running, _reason), do: "Running"
  def status_words(:finished, _reason), do: "Finished"
  def status_words(:failing, _reason), do: "Stopped by itself"
  def status_words(:interrupted, _reason), do: "Interrupted"

  def status_words(:stopped, "Stopped by " <> _rest = reason),
    do: String.trim_trailing(reason, ".")

  def status_words(:stopped, _reason), do: "Stopped"

  # -- numbers ---------------------------------------------------------------

  @doc "`6200` as `6,200`."
  @spec number(integer() | nil) :: String.t()
  def number(nil), do: "–"

  def number(n) when is_integer(n) do
    n
    |> Integer.to_string()
    |> String.replace(~r/(?<=\d)(?=(\d{3})+$)/, ",")
  end

  @doc "A number as typed: `10.0` as `10`, `0.5` as `0.5`."
  @spec plain(number()) :: String.t()
  def plain(n) when is_integer(n), do: number(n)

  def plain(n) when is_float(n) do
    rounded = Float.round(n, 2)
    if rounded == trunc(rounded), do: number(trunc(rounded)), else: to_string(rounded)
  end

  @doc "A rate a second in the unit it reads best in: `10.3 a second`, `12 a minute`."
  @spec rate(number()) :: String.t()
  def rate(per_second) when per_second >= 1, do: "#{one_decimal(per_second)} a second"

  def rate(per_second) when per_second * 60 >= 1,
    do: "#{one_decimal(per_second * 60)} a minute"

  def rate(per_second), do: "#{one_decimal(per_second * 3600)} an hour"

  defp one_decimal(n), do: plain(Float.round(n / 1, 1))

  @doc "A time in ms, or a dash for none: `48 ms`, `1.2 s`."
  @spec ms(number() | nil) :: String.t()
  def ms(nil), do: "–"
  def ms(ms) when ms >= 1000, do: "#{one_decimal(ms / 1000)} s"
  def ms(ms) when ms >= 10, do: "#{round(ms)} ms"
  def ms(ms), do: "#{one_decimal(ms)} ms"

  @doc "A length in words: `10 minutes`, `1 hour 30 minutes`, `18 seconds`."
  @spec duration(non_neg_integer()) :: String.t()
  def duration(0), do: "0 seconds"

  def duration(seconds) do
    [
      {div(seconds, 3600), "hour"},
      {seconds |> rem(3600) |> div(60), "minute"},
      {rem(seconds, 60), "second"}
    ]
    |> Enum.reject(fn {n, _unit} -> n == 0 end)
    |> Enum.map_join(" ", fn {n, unit} -> counted(n, unit) end)
  end

  @doc "`1 request`, `2 requests`."
  @spec counted(non_neg_integer(), String.t()) :: String.t()
  def counted(1, noun), do: "1 #{noun}"
  def counted(n, noun), do: "#{number(n)} #{noun}s"
end
