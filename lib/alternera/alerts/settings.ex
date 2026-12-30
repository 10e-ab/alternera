defmodule Alternera.Alerts.Settings do
  @moduledoc """
  What raises alerts, as a tenant set it: the watched rules' numbers, who
  is told and how urgent (`WatchRule`), the systems that differ
  (`WatchRuleSystem`) and the tenant's own rules (`OwnRule`). The rules
  page, the MCP tools and the watcher share these.

  A rule's stored `settings` hold only the numbers that differ from
  Alternera's (`Alerts.Rules`), and an exception's only those that differ
  from the tenant's, so a later change of a default reaches every rule
  that did not change it. Writes merge into the stored row: switching a
  rule off keeps its numbers.
  """

  require Ash.Query
  require Logger

  alias Alternera.Accounts.MemberName
  alias Alternera.Alerts.{Live, OwnRule, Rules, WatchRule, WatchRuleSystem}

  @own_fields ~w(name environment_id scope system_id ref ref_name made_by conditions compare amount unit answer status slower_ms
                 window over_after text enabled tell urgency quiet_from quiet_to)a

  @doc "The fields of an own rule a form or a copy sets."
  def own_fields, do: @own_fields

  # ── watched rules ───────────────────────────────────────────────────

  @doc """
  The watched rules with the tenant's settings (`Rules.with_settings/1`),
  each with `:systems`, where it differs (`%{place, system_id, host,
  system_name, watched, settings, numbers, note}`: a system, or a host
  nobody has named with `system_id` nil; `place` is the system's id or
  `host:<host>`, `numbers` the place's effective ones).
  """
  def rules(tenant_id, actor) do
    with {:ok, rows} <- read(WatchRule, tenant_id, actor),
         {:ok, exceptions} <- read_exceptions(tenant_id, actor) do
      by_rule = Enum.group_by(exceptions, & &1.rule)

      {:ok,
       rows
       |> Map.new(&{&1.rule, Map.from_struct(&1)})
       |> Rules.with_settings()
       |> Enum.map(fn rule ->
         systems =
           by_rule
           |> Map.get(rule.id, [])
           |> Enum.map(&exception(&1, rule.numbers))
           |> Enum.sort_by(&String.downcase(&1.system_name))

         Map.put(rule, :systems, systems)
       end)}
    end
  end

  defp exception(row, numbers) do
    %{
      place: if(row.host, do: "host:" <> row.host, else: row.system_id),
      system_id: row.system_id,
      host: row.host,
      system_name: row.host || (row.system && row.system.name) || "?",
      watched: row.watched,
      settings: row.settings,
      numbers: Map.merge(numbers, row.settings),
      note: row.note
    }
  end

  defp read_exceptions(tenant_id, actor) do
    WatchRuleSystem
    |> Ash.Query.load(:system)
    |> Ash.read(actor: actor, tenant: tenant_id)
    |> logged("Reading the systems that differ")
  end

  @doc """
  Changes a watched rule. `attrs` (atom keys, any subset): `enabled`,
  `settings` (field key => value, checked with `Rules.cast/2`; a value
  equal to Alternera's is not kept), `reset` (true drops every number back
  to Alternera's), `tell`, `urgency`, `quiet_from`, `quiet_to` ("" or nil
  for none).
  """
  def set_rule(tenant_id, actor, rule_id, attrs) do
    with %{} = rule <- Rules.get(rule_id) || {:error, "There is no rule #{rule_id}."},
         {:ok, current} <- current(WatchRule, tenant_id, actor, rule: rule_id),
         {:ok, settings} <- merged_settings(rule, current, attrs),
         {:ok, tell} <- tell(Map.get(attrs, :tell), current && current.tell) do
      Ash.create(
        WatchRule,
        %{
          rule: rule_id,
          enabled: pick(attrs, :enabled, current, true),
          settings: settings,
          tell: tell,
          urgency: pick(attrs, :urgency, current, nil),
          quiet_from: blank(pick(attrs, :quiet_from, current, nil)),
          quiet_to: blank(pick(attrs, :quiet_to, current, nil))
        },
        actor: actor,
        tenant: tenant_id
      )
    end
    |> logged("Saving rule #{rule_id}")
    |> changed(tenant_id)
  end

  defp merged_settings(rule, current, attrs) do
    base = if Map.get(attrs, :reset), do: %{}, else: (current && current.settings) || %{}

    with {:ok, given} <- Rules.cast(rule, Map.get(attrs, :settings) || %{}) do
      defaults = Rules.defaults(rule)

      {:ok,
       base
       |> Map.merge(given)
       |> Map.reject(fn {key, value} -> Map.get(defaults, key) == value end)}
    end
  end

  @doc """
  Sets how `place` (a system's id, or `host:<host>` for a host nobody has
  named) differs from a watched rule: `watched` (false: not watched by
  it), `settings` (its own numbers; a value equal to the tenant's is not
  kept) and `note`.
  """
  def set_rule_system(tenant_id, actor, rule_id, place, attrs) do
    {system_id, host} = place(place)

    with %{} = rule <- Rules.get(rule_id) || {:error, "There is no rule #{rule_id}."},
         {:ok, rules} <- rules(tenant_id, actor),
         numbers = Enum.find(rules, &(&1.id == rule_id)).numbers,
         {:ok, current} <- current_place(tenant_id, actor, rule_id, system_id, host),
         {:ok, given} <- Rules.cast(rule, Map.get(attrs, :settings) || %{}) do
      settings =
        ((current && current.settings) || %{})
        |> Map.merge(given)
        |> Map.reject(fn {key, value} -> Map.get(numbers, key) == value end)

      Ash.create(
        WatchRuleSystem,
        %{
          rule: rule_id,
          system_id: system_id,
          host: host,
          watched: pick(attrs, :watched, current, true),
          settings: settings,
          note: blank(pick(attrs, :note, current, nil))
        },
        actor: actor,
        tenant: tenant_id
      )
    end
    |> logged("Saving how a system differs from #{rule_id}")
    |> changed(tenant_id)
  end

  @doc "Makes a place (as for `set_rule_system/5`) the same as the rest again for a watched rule."
  def drop_rule_system(tenant_id, actor, rule_id, place) do
    {system_id, host} = place(place)

    with {:ok, row} when not is_nil(row) <-
           current_place(tenant_id, actor, rule_id, system_id, host) do
      Ash.destroy(row, actor: actor, tenant: tenant_id)
    end
    |> case do
      {:ok, nil} -> :ok
      other -> other
    end
    |> logged("Dropping how a system differs from #{rule_id}")
    |> changed(tenant_id)
  end

  # ── own rules ───────────────────────────────────────────────────────

  @doc "The tenant's own rules, by name, with their system."
  def own_rules(tenant_id, actor) do
    OwnRule
    |> Ash.Query.sort(name: :asc)
    |> Ash.Query.load(:system)
    |> Ash.read(actor: actor, tenant: tenant_id)
    |> logged("Reading the own rules")
  end

  @doc "One own rule by id, or `{:ok, nil}`."
  def own_rule(tenant_id, actor, id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} ->
        OwnRule
        |> Ash.Query.filter(id == ^id)
        |> Ash.Query.load(:system)
        |> Ash.read_one(actor: actor, tenant: tenant_id)

      :error ->
        {:ok, nil}
    end
  end

  @doc "Adds an own rule; the proxy counts it from the next call on, on every node."
  def create_own_rule(tenant_id, actor, attrs) do
    with {:ok, attrs} <- own_attrs(attrs),
         {:ok, rule} <-
           Ash.create(OwnRule, Map.put(attrs, :created_by, who(actor)),
             actor: actor,
             tenant: tenant_id,
             load: [:system]
           ) do
      Live.changed(tenant_id)
      {:ok, rule}
    end
    |> logged("Adding an own rule")
  end

  @doc "Changes an own rule."
  def update_own_rule(%OwnRule{} = rule, actor, attrs) do
    with {:ok, attrs} <- own_attrs(attrs),
         {:ok, rule} <-
           Ash.update(rule, attrs, actor: actor, tenant: rule.tenant_id, load: [:system]) do
      Live.changed(rule.tenant_id)
      {:ok, rule}
    end
    |> logged("Changing own rule #{rule.id}")
  end

  @doc "Deletes an own rule."
  def delete_own_rule(%OwnRule{} = rule, actor) do
    with :ok <- Ash.destroy(rule, actor: actor, tenant: rule.tenant_id) do
      Live.changed(rule.tenant_id)
      :ok
    end
    |> logged("Deleting own rule #{rule.id}")
  end

  @doc "An own rule's attributes as a form or a call gives them, blanks as nil and unknown keys left out."
  @spec own_attrs(map()) :: {:ok, map()} | {:error, String.t()}
  def own_attrs(attrs) do
    attrs = Map.new(attrs, fn {k, v} -> {to_key(k), v} end)

    with {:ok, tell} <- tell(Map.get(attrs, :tell), nil) do
      attrs =
        attrs
        |> Map.take(@own_fields)
        |> Map.new(fn
          {key, value}
          when key in [
                 :text,
                 :quiet_from,
                 :quiet_to,
                 :system_id,
                 :ref,
                 :ref_name,
                 :made_by,
                 :environment_id
               ] ->
            {key, blank(value)}

          other ->
            other
        end)

      {:ok, if(Map.has_key?(attrs, :tell), do: Map.put(attrs, :tell, tell), else: attrs)}
    end
  end

  defp to_key(key) when is_atom(key), do: key

  defp to_key(key) when is_binary(key) do
    Enum.find(@own_fields, :__unknown__, &(Atom.to_string(&1) == key))
  end

  # ── shared ──────────────────────────────────────────────────────────

  @doc """
  Checks a `tell` map: the booleans `decides`, `looks_after`, `is_told`,
  `mail` and `also`, a list of person ids. Missing keys keep `current`'s,
  then `Rules.default_tell/0`'s.
  """
  def tell(nil, current), do: {:ok, current || %{}}

  def tell(given, current) when is_map(given) do
    given = Map.new(given, fn {k, v} -> {to_string(k), v} end)

    cond do
      Enum.any?(
        ~w(decides looks_after is_told mail),
        &(Map.has_key?(given, &1) and not is_boolean(given[&1]))
      ) ->
        {:error, "who is told takes true or false for decides, looks_after, is_told and mail"}

      Map.has_key?(given, "also") and not is_list(given["also"]) ->
        {:error, "also is a list of person ids"}

      true ->
        {:ok,
         (current || %{})
         |> Map.merge(Map.take(given, ~w(decides looks_after is_told mail also)))}
    end
  end

  def tell(_given, _current), do: {:error, "who is told is a map"}

  @doc """
  The rule's effective settings for a subject (a system's id, or
  `{:host, host}` for a host nobody has named): `{:watched, numbers}` or
  `:not_watched`.
  """
  def for_system(rule, {:host, host}), do: for_place(rule, "host:" <> host)
  def for_system(rule, system_id), do: for_place(rule, system_id)

  defp for_place(rule, place) do
    case Enum.find(Map.get(rule, :systems, []), &(&1.place == place)) do
      nil -> {:watched, rule.numbers}
      %{watched: false} -> :not_watched
      %{numbers: numbers} -> {:watched, numbers}
    end
  end

  @doc "Whether `time` (a `DateTime`, UTC) is in the quiet hours `from`..`to` (HH:MM)."
  def quiet?(from, to, time \\ DateTime.utc_now())
  def quiet?(from, to, _time) when from in [nil, ""] or to in [nil, ""], do: false

  def quiet?(from, to, time) do
    now = time.hour * 60 + time.minute
    {from, to} = {minutes(from), minutes(to)}

    if from <= to, do: now >= from and now < to, else: now >= from or now < to
  end

  defp minutes(<<h::binary-size(2), ":", m::binary-size(2)>>),
    do: String.to_integer(h) * 60 + String.to_integer(m)

  defp read(resource, tenant_id, actor) do
    resource
    |> Ash.read(actor: actor, tenant: tenant_id)
    |> logged("Reading #{inspect(resource)}")
  end

  # A place: `host:<host>` for a host nobody has named, else a system's id.
  defp place("host:" <> host), do: {nil, String.downcase(String.trim(host))}
  defp place(system_id), do: {system_id, nil}

  defp current_place(tenant_id, actor, rule_id, nil, host) do
    WatchRuleSystem
    |> Ash.Query.filter(rule == ^rule_id and is_nil(system_id) and host == ^host)
    |> Ash.read_one(actor: actor, tenant: tenant_id)
  end

  defp current_place(tenant_id, actor, rule_id, system_id, _host) do
    WatchRuleSystem
    |> Ash.Query.filter(rule == ^rule_id and system_id == ^system_id and is_nil(host))
    |> Ash.read_one(actor: actor, tenant: tenant_id)
  end

  defp current(resource, tenant_id, actor, filters) do
    resource
    |> Ash.Query.filter(^filters)
    |> Ash.read_one(actor: actor, tenant: tenant_id)
  end

  defp pick(attrs, key, current, default) do
    case Map.fetch(attrs, key) do
      {:ok, value} -> value
      :error -> if current, do: Map.get(current, key), else: default
    end
  end

  defp blank(value) when is_binary(value),
    do: if(String.trim(value) == "", do: nil, else: String.trim(value))

  defp blank(value), do: value

  defp who(%{email: email} = user) when not is_nil(email), do: MemberName.shown(user)
  defp who(_actor), do: "Alternera"

  defp changed({:error, _} = result, _tenant_id), do: result

  defp changed(result, tenant_id) do
    Live.changed(tenant_id)
    result
  end

  defp logged({:error, error} = result, what) do
    Logger.error("#{what} failed: #{inspect(error)}")
    result
  end

  defp logged(result, _what), do: result
end
