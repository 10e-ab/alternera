defmodule ReactiveProxy.HostPattern.Upgrade do
  @moduledoc """
  Rewrites a pipeline's or a test's host, as stored before the Host field
  was restricted, into the form `HostPattern.validate_match_host/1`
  accepts: any host, an exact host or `*.suffix`, with no port and no
  `host` condition.

    * A `:port` on the host becomes a Port condition (`equals`, the port
      as an integer), which matches the same requests: both read
      `HttpUtils.extract_port_from_request/1`. `*:8443` becomes any host
      plus a Port condition.
    * A regular expression that only spells one host (`^api\\.example\\.com$`,
      optionally ending in `(:\\d+)?`, which the port-less request host
      never needed) becomes that host. `^.*$` and `.*` become any host.
    * An enabled `host` condition moves into the Host field when the Host
      field is any host, or narrows it when one host nests in the other
      (`a.example.com` inside `*.example.com`), but
      only as far as it matched: `equals` with an exact host without a port
      (it compared hosts literally), `wildcard` or `matches` with an exact
      host or `*.suffix` without a port, or a regex spelling one host. A
      `wildcard` of `*` matched every host and is dropped. A disabled one is
      dropped: it never took part in matching. One that never matched a host
      (`equals` with a glob, a regex or a port, `wildcard` with a port or a
      regex spelling of any host) is unconvertible, so the row is disabled
      rather than widened.

  Anything else cannot be said with the restricted Host field (a glob, a
  regular expression that matches more than one host, a host condition
  with `starts_with`, `contains` or `regex`, a negated one, one carrying a
  `{{VARIABLE}}`, two different hosts) and comes back as `{:unconvertible,
  reason}`. The callers keep such a row as it is and disable it
  (`Repo.Migrations.RestrictHostPatterns`) or refuse it (an import).
  """

  alias ReactiveProxy.HostPattern
  alias ReactiveProxy.Pipelines

  @host_operators ["equals", "wildcard", "matches"]

  @typedoc "`:any` for any host, else the host text the Host field stores."
  @type host :: :any | String.t()

  @doc """
  Upgrades `host_pattern` and `conditions` (a list, an index-keyed map as
  tests store them, or nil). Returns the new host (`:any` or text) and the
  conditions in the shape they came in, or `{:unconvertible, reason}`.

      iex> ReactiveProxy.HostPattern.Upgrade.upgrade("mule.local:443", [])
      {:ok, "mule.local", [%{"type" => "port", "operator" => "equals", "value" => 443}]}

      iex> ReactiveProxy.HostPattern.Upgrade.upgrade("^hello\\\\.com$", nil)
      {:ok, "hello.com", nil}

      iex> ReactiveProxy.HostPattern.Upgrade.upgrade("api-*.example.com", [])
      {:unconvertible, "the host pattern \\"api-*.example.com\\" is a glob or a regular expression"}
  """
  @spec upgrade(String.t() | nil, term()) ::
          {:ok, host(), term()} | {:unconvertible, String.t()}
  def upgrade(host_pattern, conditions) do
    with {:ok, host, port} <- host_field(host_pattern),
         {:ok, host, port, kept} <- lift_host_conditions(entries(conditions), host, port) do
      {:ok, host, rebuild(conditions, kept, port)}
    end
  end

  @doc "Whether `upgrade/2` would change anything: the row is already in the restricted form."
  @spec current?(String.t() | nil, term()) :: boolean()
  def current?(host_pattern, conditions) do
    HostPattern.validate_match_host(host_pattern) == :ok and
      not Enum.any?(entries(conditions), fn {_key, condition} -> host_condition?(condition) end)
  end

  # -- the Host field ---------------------------------------------------------

  defp host_field(pattern) when pattern in [nil, ""], do: {:ok, :any, nil}

  defp host_field(pattern) when is_binary(pattern) do
    text = String.trim(pattern)

    case literal_regex_host(text) do
      {:ok, host} -> host_field(host)
      :error -> parsed_host_field(text)
    end
  end

  defp host_field(pattern),
    do: {:unconvertible, "the host pattern #{inspect(pattern)} is not text"}

  defp parsed_host_field(text) do
    case HostPattern.parse(text) do
      {:ok, :any} ->
        {:ok, :any, nil}

      {:ok, {tier, host, port}} when tier in [:exact, :suffix] ->
        {:ok, if(tier == :suffix, do: "*." <> host, else: host), port}

      {:ok, {:pattern, regex, port}} ->
        if Regex.source(regex) == "^.*$",
          do: {:ok, :any, port},
          else:
            {:unconvertible,
             "the host pattern #{inspect(text)} is a glob or a regular expression"}

      {:error, _reason} ->
        {:unconvertible, "the host pattern #{inspect(text)} does not parse"}
    end
  end

  # `^` + one host's labels with `\.` (and `\-`) escapes + `$`, optionally
  # with `(:\d+)?` before the `$`. Anything else is a real regex.
  @literal_regex ~r/\A\^((?:[A-Za-z0-9-]|\\\.|\\-)+)(?:\(:\\d\+\)\?)?\$\z/

  defp literal_regex_host(text) do
    case Regex.run(@literal_regex, text, capture: :all_but_first) do
      [escaped] ->
        host =
          escaped |> String.replace("\\.", ".") |> String.replace("\\-", "-") |> String.downcase()

        if HostPattern.labels?(host), do: {:ok, host}, else: :error

      _ ->
        :error
    end
  end

  # -- host conditions --------------------------------------------------------

  defp lift_host_conditions(entries, host, port) do
    Enum.reduce_while(entries, {:ok, host, port, []}, fn {_key, condition} = entry,
                                                         {:ok, host, port, kept} ->
      if host_condition?(condition) do
        case lift(condition, host, port) do
          {:ok, host, port} -> {:cont, {:ok, host, port, kept}}
          {:unconvertible, _reason} = refusal -> {:halt, refusal}
        end
      else
        {:cont, {:ok, host, port, kept ++ [entry]}}
      end
    end)
  end

  defp host_condition?(condition), do: is_map(condition) and Map.get(condition, "type") == "host"

  defp lift(condition, host, port) do
    value = condition_value(condition)

    cond do
      Map.get(condition, "enabled", true) in [false, nil] ->
        {:ok, host, port}

      Pipelines.Matcher.negated?(condition) ->
        {:unconvertible, "a negated host condition (#{inspect(value)})"}

      is_binary(value) and String.contains?(value, "{{") ->
        {:unconvertible, "a host condition carrying a variable (#{inspect(value)})"}

      operator(condition) not in @host_operators ->
        {:unconvertible,
         "a host condition with operator #{inspect(operator(condition))} (#{inspect(value)})"}

      operator(condition) == "equals" ->
        lift_equals(value, host, port)

      true ->
        lift_wildcard(value, host, port)
    end
  end

  # What each operator matched decides what may be lifted: a condition is
  # never widened. `equals` compared normalised hosts literally
  # (`Matching.Conditions`' `host_equal?`), and a value with a port never
  # equalled the port-less request host: only an exact host without a port
  # lifts.
  defp lift_equals(value, host, port) do
    case HostPattern.parse(String.trim(value)) do
      {:ok, {:exact, exact, nil}} -> merge(host, port, exact, nil, value)
      _other -> never_matched("equals", value)
    end
  end

  # `wildcard` (`matches`) read the value with `HostPattern.parse/1`, but a
  # value with a port never matched (the request port is unknown there), and
  # any-host spellings other than `*` fell back to a literal glob that
  # matched nothing. `*` matched every host, so it is dropped.
  defp lift_wildcard(value, host, port) do
    if String.trim(value) == "*" do
      {:ok, host, port}
    else
      case host_field(value) do
        {:ok, :any, _port} -> never_matched("wildcard", value)
        {:ok, lifted, nil} -> merge(host, port, lifted, nil, value)
        {:ok, _lifted, _port} -> never_matched("wildcard", value)
        {:unconvertible, _reason} = refusal -> refusal
      end
    end
  end

  defp never_matched(operator, value),
    do:
      {:unconvertible,
       "a host condition that never matched a host (#{operator} #{inspect(value)})"}

  defp merge(host, port, lifted, lifted_port, value) do
    cond do
      lifted == :any and lifted_port == nil -> {:ok, host, port}
      port != nil and lifted_port != nil and port != lifted_port -> two_hosts(value)
      host == :any -> {:ok, lifted, port || lifted_port}
      lifted == :any -> {:ok, host, port || lifted_port}
      narrower = narrower(host, lifted) -> {:ok, narrower, port || lifted_port}
      true -> two_hosts(value)
    end
  end

  # Both must hold, so one inside the other is the narrower one: the same
  # host, an exact host below a `*.suffix`, or a deeper suffix. Hosts that
  # do not nest are two hosts.
  defp narrower(a, b) do
    case {HostPattern.parse(a), HostPattern.parse(b)} do
      {same, same} -> a
      {{:ok, {:suffix, suffix, _}}, {:ok, {_tier, inner, _}}} -> if below?(inner, suffix), do: b
      {{:ok, {_tier, inner, _}}, {:ok, {:suffix, suffix, _}}} -> if below?(inner, suffix), do: a
      _otherwise -> nil
    end
  end

  defp below?(host, suffix), do: String.ends_with?(host, "." <> suffix)

  defp two_hosts(value),
    do:
      {:unconvertible,
       "a host condition (#{inspect(value)}) naming another host than the Host field"}

  defp condition_value(condition) do
    case Map.get(condition, "value") || Map.get(condition, "pattern") do
      value when is_binary(value) -> value
      value when is_number(value) -> to_string(value)
      _ -> ""
    end
  end

  defp operator(condition) do
    Map.get(condition, "operator") || Map.get(condition, "comparison") || "equals"
  end

  # -- conditions shape -------------------------------------------------------

  # The conditions as `{key, condition}` in the order the editor shows them:
  # a list's position (key nil), or a test's index-keyed map ("0", "1",
  # "cond_3", …) by the number its key ends in, as `Testing.TestHost` reads it.
  defp entries(list) when is_list(list), do: Enum.map(list, &{nil, &1})

  defp entries(map) when is_map(map),
    do: map |> Enum.to_list() |> Enum.sort_by(fn {key, _condition} -> sort_key(key) end)

  defp entries(_other), do: []

  # The kept conditions in the shape they came in. A map keeps every key it
  # had but a lifted host condition's, so a row nothing was lifted from comes
  # back as it was; a new Port condition goes under the next free number.
  defp rebuild(list, kept, port) when is_list(list),
    do: kept |> Enum.map(&elem(&1, 1)) |> add_port(port)

  defp rebuild(map, kept, port) when is_map(map) do
    kept = Map.new(kept)

    case port_condition(port) do
      nil ->
        kept

      condition ->
        if condition in Map.values(kept), do: kept, else: Map.put(kept, next_key(map), condition)
    end
  end

  defp rebuild(_none, [], nil), do: nil
  defp rebuild(_none, kept, port), do: rebuild([], kept, port)

  defp add_port(list, port) do
    case port_condition(port) do
      nil -> list
      condition -> if condition in list, do: list, else: list ++ [condition]
    end
  end

  defp port_condition(nil), do: nil
  defp port_condition(port), do: %{"type" => "port", "operator" => "equals", "value" => port}

  defp next_key(map) do
    next =
      map
      |> Map.keys()
      |> Enum.map(&sort_key/1)
      |> Enum.flat_map(fn
        {0, number, _text} -> [number]
        _ -> []
      end)
      |> Enum.max(fn -> -1 end)

    Integer.to_string(next + 1)
  end

  defp sort_key(key) do
    text = to_string(key)

    case Regex.run(~r/(\d+)$/, text) do
      [_, digits] -> {0, String.to_integer(digits), text}
      nil -> {1, 0, text}
    end
  end
end
