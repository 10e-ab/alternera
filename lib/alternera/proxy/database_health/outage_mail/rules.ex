defmodule Alternera.Proxy.DatabaseHealth.OutageMail.Rules do
  @moduledoc """
  Which mails about the database are due: what `OutageMail` saw last and when,
  without processes or a clock.

    * A state must last a minute before it is told of, and "it is back" is told
      only when "it is gone" was.
    * At most one mail of a kind in an hour. What is held back is counted, and
      the next of that kind says how many times.
    * When the database has gone or come back three times within an hour one mail
      says that it is unstable, and after that one an hour, until it has been
      the same for an hour, which is told of too.
    * A spool that is 80 % full is told of once, and again only after it has
      been under 70 %.
  """

  @lasts_s 60
  @hour_s 3_600
  @changes 3
  @full 80
  @empty_again 70

  @type seen :: :online | :cannot_save | :offline
  @type kind :: :offline | :cannot_save | :back | :spool | :unstable | :steady

  @type t :: %{
          # What the database is, and since when.
          seen: seen(),
          since: DateTime.t(),
          # When it went away, and as what that was told.
          away_since: DateTime.t() | nil,
          told: nil | :offline | :cannot_save,
          # When it went or came back in the last hour.
          changes: [DateTime.t()],
          unstable?: boolean(),
          spool_told?: boolean(),
          sent: %{optional(kind()) => DateTime.t()},
          held_back: %{optional(kind()) => pos_integer()}
        }

  @typedoc "A mail that is due. `held_back` is how many of its kind were not sent before it."
  @type mail :: %{kind: kind(), held_back: non_neg_integer(), away_since: DateTime.t() | nil}

  @spec new(DateTime.t()) :: t()
  def new(now) do
    %{
      seen: :online,
      since: now,
      away_since: nil,
      told: nil,
      changes: [],
      unstable?: false,
      spool_told?: false,
      sent: %{},
      held_back: %{}
    }
  end

  @doc "The state after the database was `seen` with its spool `full` percent full, and the mails that are due."
  @spec look(t(), seen(), number(), DateTime.t()) :: {t(), [mail()]}
  def look(state, seen, full, now) do
    state = state |> see(seen, now) |> forget_changes(now)
    {state, about_state} = tell_state(state, now)
    {state, about_spool} = tell_spool(state, full, now)
    {state, about_state ++ about_spool}
  end

  defp see(%{seen: seen} = state, seen, _now), do: state

  # From offline to read-only is no return.
  defp see(state, seen, now) do
    state = if away?(state.seen) == away?(seen), do: state, else: turn(state, seen, now)
    %{state | seen: seen, since: now}
  end

  # A return that lasts less than a minute belongs to the same outage.
  defp turn(state, seen, now) do
    away_since = if away?(seen), do: state.away_since || now, else: state.away_since
    %{state | changes: [now | state.changes], away_since: away_since}
  end

  defp away?(seen), do: seen != :online

  defp forget_changes(state, now),
    do: %{state | changes: Enum.filter(state.changes, &(seconds(&1, now) < @hour_s))}

  defp tell_state(%{unstable?: true} = state, now) do
    cond do
      state.changes == [] ->
        {state, mails} = send_mail(state, :steady, now)

        {%{state | unstable?: false, told: if(away?(state.seen), do: state.seen)} |> settle(),
         mails}

      seconds(state.sent.unstable, now) >= @hour_s ->
        send_mail(state, :unstable, now)

      true ->
        {state, []}
    end
  end

  defp tell_state(state, now) do
    lasted? = seconds(state.since, now) >= @lasts_s

    cond do
      length(state.changes) >= @changes ->
        send_mail(%{state | unstable?: true}, :unstable, now)

      not lasted? ->
        {state, []}

      away?(state.seen) and state.told != state.seen ->
        limited(%{state | told: state.seen}, state.seen, now)

      not away?(state.seen) and state.away_since != nil ->
        {told, mails} = if state.told, do: limited(state, :back, now), else: {state, []}
        {settle(%{told | told: nil}), mails}

      true ->
        {state, []}
    end
  end

  # What is over is forgotten.
  defp settle(%{seen: :online} = state), do: %{state | away_since: nil}
  defp settle(state), do: state

  defp tell_spool(%{spool_told?: false} = state, full, now) when full >= @full,
    do: limited(%{state | spool_told?: true}, :spool, now)

  defp tell_spool(%{spool_told?: true} = state, full, _now) when full < @empty_again,
    do: {%{state | spool_told?: false}, []}

  defp tell_spool(state, _full, _now), do: {state, []}

  defp limited(state, kind, now) do
    case state.sent[kind] do
      %DateTime{} = sent when kind != :back ->
        if seconds(sent, now) < @hour_s,
          do: {%{state | held_back: Map.update(state.held_back, kind, 1, &(&1 + 1))}, []},
          else: send_mail(state, kind, now)

      # Whoever was told that it is gone is told that it is back.
      _first_or_back ->
        send_mail(state, kind, now)
    end
  end

  defp send_mail(state, kind, now) do
    mail = %{
      kind: kind,
      held_back: Map.get(state.held_back, kind, 0),
      away_since: state.away_since
    }

    {%{
       state
       | sent: Map.put(state.sent, kind, now),
         held_back: Map.delete(state.held_back, kind)
     }, [mail]}
  end

  defp seconds(from, to), do: DateTime.diff(to, from)
end
