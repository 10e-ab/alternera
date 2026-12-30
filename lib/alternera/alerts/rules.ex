defmodule Alternera.Alerts.Rules do
  @moduledoc """
  Alternera's own watching: the fixed rules it checks on all traffic,
  whether or not a host has been named as a system, on from the start.
  Each has the numbers a tenant admin can change (`Alerts.WatchRule`), a
  system or an unnamed host can differ in (`Alerts.WatchRuleSystem`), and
  Alternera's defaults. `about` says what its alerts are about.

  A rule's `fields` are its numbers and choices, in the order its sentence
  names them: `{key, kind, default, opts}`, `kind` `:integer` (with `min`
  and `max`) or `:choice` (with `options`, `[{value, label}]`).
  `watched?/1` says which rules `Alerts.Watcher` checks today; the others
  are listed and keep their numbers for when Alternera records what they
  need (the certificates a system presents, the age of a queue's oldest
  message).
  """

  @answers [
    {"failed", "refused and 5xx answers"},
    {"any_error", "refused, 4xx and 5xx answers"},
    {"refused", "refused calls only"}
  ]

  @measures [
    {"typical", "typical answer"},
    {"p95", "slowest 5%"},
    {"p99", "slowest 1%"}
  ]

  @refusals [
    {"refused", "401, 403 and 429"},
    {"429", "429 only"},
    {"any_4xx", "any 4xx"}
  ]

  @against [{"usual", "the usual for the hour"}, {"fixed", "a fixed time"}]

  @rules [
    %{
      id: "failing",
      what: "Calls are refused or fail",
      about: nil,
      watched: true,
      fields: [
        {"share", :integer, 20, min: 1, max: 100, unit: "%"},
        {"counting", :choice, "failed", options: @answers},
        {"window", :integer, 5, min: 1, max: 60, unit: "minutes"},
        {"min_calls", :integer, 10, min: 1, max: 100_000, unit: "calls"},
        {"over_after", :integer, 10, min: 1, max: 1440, unit: "minutes"}
      ],
      default_urgency: :high
    },
    %{
      id: "slow",
      what: "Answers are slow",
      about: nil,
      watched: true,
      fields: [
        {"measure", :choice, "typical", options: @measures},
        {"times", :integer, 3, min: 1, max: 1000, unit: "times"},
        {"against", :choice, "usual", options: @against},
        {"fixed_ms", :integer, 2000, min: 1, max: 600_000, unit: "ms"},
        {"window", :integer, 10, min: 1, max: 60, unit: "minutes"},
        {"over_after", :integer, 10, min: 1, max: 1440, unit: "minutes"}
      ],
      default_urgency: :normal
    },
    %{
      id: "quiet",
      what: "A system goes quiet",
      about: nil,
      watched: true,
      fields: [
        {"hours", :integer, 24, min: 1, max: 720, unit: "hours"},
        {"weekdays_only", :choice, "no", options: [{"no", "every day"}, {"yes", "weekdays"}]},
        {"active_days", :integer, 5, min: 1, max: 7, unit: "days"}
      ],
      default_urgency: :normal
    },
    %{
      id: "certificate",
      what: "A certificate or key is about to run out",
      about: nil,
      watched: false,
      fields: [
        {"days", :integer, 90, min: 1, max: 730, unit: "days"},
        {"again_at", :integer, 30, min: 1, max: 730, unit: "days"},
        {"last_at", :integer, 7, min: 1, max: 730, unit: "days"}
      ],
      default_urgency: :normal
    },
    %{
      id: "unreachable",
      what: "A host cannot be reached",
      about: nil,
      watched: true,
      fields: [{"minutes", :integer, 3, min: 1, max: 1440, unit: "minutes"}],
      default_urgency: :high
    },
    %{
      id: "queue",
      what: "Messages pile up on a queue",
      about: "About the pipeline that reads the queue",
      watched: false,
      fields: [{"minutes", :integer, 15, min: 1, max: 10_080, unit: "minutes"}],
      default_urgency: :normal
    },
    %{
      id: "client_refused",
      what: "A client is refused",
      about: "About an API you publish and the client",
      watched: true,
      fields: [
        {"count", :integer, 100, min: 1, max: 1_000_000, unit: "answers"},
        {"counting", :choice, "refused", options: @refusals},
        {"window", :integer, 60, min: 1, max: 60, unit: "minutes"},
        {"over_after", :integer, 30, min: 1, max: 1440, unit: "minutes"}
      ],
      default_urgency: :normal
    },
    %{
      id: "schedule",
      what: "A schedule did not run",
      about: "About a pipeline",
      watched: true,
      fields: [{"minutes", :integer, 10, min: 1, max: 1440, unit: "minutes"}],
      default_urgency: :high
    },
    %{
      id: "not_inspected",
      what: "HTTPS could not be inspected",
      about: "About the hosts",
      watched: true,
      fields: [
        {"count", :integer, 1, min: 1, max: 1_000_000, unit: "connections"},
        {"window", :integer, 10, min: 1, max: 60, unit: "minutes"},
        {"over_after", :integer, 30, min: 1, max: 1440, unit: "minutes"}
      ],
      default_urgency: :low
    }
  ]

  @urgencies [:low, :normal, :high]

  @doc "The rules, in the order the page lists them."
  def all, do: @rules

  @doc "The rule with `id`, or nil."
  def get(id), do: Enum.find(@rules, &(&1.id == id))

  @doc "The rule ids."
  def ids, do: Enum.map(@rules, & &1.id)

  @doc "Whether the watcher checks the rule today."
  def watched?(id), do: match?(%{watched: true}, get(id))

  @doc "The urgencies, lowest first."
  def urgencies, do: @urgencies

  @doc "Alternera's numbers for `rule`: `%{key => default}`."
  def defaults(%{fields: fields}),
    do: Map.new(fields, fn {key, _, default, _} -> {key, default} end)

  def defaults(id) when is_binary(id), do: id |> get() |> defaults()

  @doc """
  Checks and normalises `params` (string keys, string or integer values)
  against `rule`'s fields: `{:ok, settings}` with only the keys given,
  or `{:error, message}` naming the first bad one.
  """
  def cast(rule, params) when is_map(params) do
    Enum.reduce_while(rule.fields, {:ok, %{}}, fn {key, kind, _default, opts}, {:ok, acc} ->
      case Map.fetch(params, key) do
        :error -> {:cont, {:ok, acc}}
        {:ok, value} -> cast_field(key, kind, value, opts, acc)
      end
    end)
  end

  defp cast_field(key, :integer, value, opts, acc) do
    with {:ok, n} <- to_int(value),
         true <- n >= opts[:min] and n <= opts[:max] do
      {:cont, {:ok, Map.put(acc, key, n)}}
    else
      _ ->
        {:halt,
         {:error, "#{label(key)} must be a whole number from #{opts[:min]} to #{opts[:max]}"}}
    end
  end

  # A value that is no text, number or atom (a map or a list of a file
  # edited by hand) is no choice, and `to_string/1` would raise on it.
  defp cast_field(key, :choice, value, opts, acc)
       when is_binary(value) or is_atom(value) or is_number(value) do
    value = to_string(value)

    if Enum.any?(opts[:options], fn {option, _} -> option == value end),
      do: {:cont, {:ok, Map.put(acc, key, value)}},
      else: {:halt, {:error, "#{label(key)} is not one of the choices"}}
  end

  defp cast_field(key, :choice, _value, _opts, _acc),
    do: {:halt, {:error, "#{label(key)} is not one of the choices"}}

  defp to_int(n) when is_integer(n), do: {:ok, n}

  defp to_int(text) when is_binary(text) do
    case Integer.parse(String.trim(text)) do
      {n, ""} -> {:ok, n}
      _ -> :error
    end
  end

  defp to_int(_value), do: :error

  defp label(key), do: key |> String.replace("_", " ") |> String.capitalize()

  @doc "The label of a choice's value, for a sentence."
  def choice_label(rule, key, value) do
    case Enum.find(rule.fields, &(elem(&1, 0) == key)) do
      {_, :choice, _, opts} ->
        Enum.find_value(opts[:options], value, fn {v, l} -> v == value && l end)

      _ ->
        value
    end
  end

  @doc """
  The rule's sentence with `settings` (Alternera's numbers under them), as
  the list of rules shows it.
  """
  def sentence(rule, settings \\ %{})

  def sentence(%{id: "failing"} = rule, settings) do
    s = Map.merge(defaults(rule), settings)

    "More than #{s["share"]}% of at least #{s["min_calls"]} calls fail " <>
      "(#{choice_label(rule, "counting", s["counting"])}) over #{s["window"]} minutes"
  end

  def sentence(%{id: "slow"} = rule, settings) do
    s = Map.merge(defaults(rule), settings)

    against =
      if s["against"] == "fixed",
        do: "#{s["fixed_ms"]} ms",
        else: "#{s["times"]} times the usual for the hour"

    "The #{choice_label(rule, "measure", s["measure"])} takes more than #{against} for #{s["window"]} minutes"
  end

  def sentence(%{id: "quiet"} = rule, settings) do
    s = Map.merge(defaults(rule), settings)
    days = if s["weekdays_only"] == "yes", do: " weekday", else: ""

    "No calls for #{s["hours"]}#{days} hours to a system that had calls on #{s["active_days"]} of the last 7 days"
  end

  def sentence(%{id: "certificate"} = rule, settings) do
    s = Map.merge(defaults(rule), settings)
    "#{s["days"]} days before, again at #{s["again_at"]} and #{s["last_at"]}"
  end

  def sentence(%{id: "unreachable"} = rule, settings) do
    s = Map.merge(defaults(rule), settings)
    "No connection for #{s["minutes"]} minutes"
  end

  def sentence(%{id: "client_refused"} = rule, settings) do
    s = Map.merge(defaults(rule), settings)

    "A client gets more than #{s["count"]} answers of #{choice_label(rule, "counting", s["counting"])} " <>
      "from an API you publish in #{s["window"]} minutes"
  end

  def sentence(%{id: "schedule"} = rule, settings) do
    s = Map.merge(defaults(rule), settings)
    "A scheduled pipeline has not started #{s["minutes"]} minutes after its time"
  end

  def sentence(%{id: "not_inspected"} = rule, settings) do
    s = Map.merge(defaults(rule), settings)

    "No certificate could be made for at least #{s["count"]} HTTPS " <>
      "#{if s["count"] == 1, do: "connection", else: "connections"} in #{s["window"]} minutes, " <>
      "so they were passed through unread"
  end

  def sentence(%{id: "queue"} = rule, settings) do
    s = Map.merge(defaults(rule), settings)
    "The oldest message is more than #{s["minutes"]} minutes old"
  end

  @doc """
  The rules with a tenant's settings applied. `settings` is `%{rule_id =>
  %WatchRule{}}`-like maps with `:enabled`, `:settings`, `:tell`, `:urgency`,
  `:quiet_from`, `:quiet_to`; each rule gains those, `:numbers` (its
  defaults under the tenant's own), and `:changed` (the keys that differ
  from Alternera's).
  """
  def with_settings(settings) do
    Enum.map(@rules, fn rule ->
      row = Map.get(settings, rule.id, %{})
      own = Map.get(row, :settings) || %{}

      rule
      |> Map.put(:enabled, Map.get(row, :enabled, true))
      |> Map.put(:numbers, Map.merge(defaults(rule), own))
      |> Map.put(:changed, Map.keys(own))
      |> Map.put(:tell, Map.merge(default_tell(), Map.get(row, :tell) || %{}))
      |> Map.put(:urgency, Map.get(row, :urgency) || rule.default_urgency)
      |> Map.put(:quiet_from, Map.get(row, :quiet_from))
      |> Map.put(:quiet_to, Map.get(row, :quiet_to))
    end)
  end

  @doc """
  Who is told, before a rule says otherwise: the people who decide about,
  look after or are told about anything the alert is about, by mail when
  they have no login, and nobody else.
  """
  def default_tell,
    do: %{
      "decides" => true,
      "looks_after" => true,
      "is_told" => true,
      "mail" => true,
      "also" => []
    }
end
