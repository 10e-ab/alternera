defmodule Alternera.Alerts.ReleaseCheck do
  @moduledoc """
  What a release does to the alert rules of the environment it goes live
  in. Alert rules are not part of a release and a release never changes
  one (`Alerts.OwnRule` works at once in the environment it watches); this
  only checks and warns, for the Releases tab's Activate…, Make live in…
  and Promote, and for the comparison's "Alert rules" section.

  ## Which rules

  The own rules that watch the environment, are on, and are about a
  pipeline the change touches: a rule on the calls a pipeline made
  (`made_by`) or on all of a pipeline's calls (scope `:pipeline`). A rule
  about a system or a host alone is not about any one pipeline and is not
  checked: other traffic may reach it whatever a release does. Beside
  them, every "Raise an alert" step the release changes or removes.

  ## How a rule is matched against a step

  A Request step's call is read from its settings: the method, and the URL
  with its tenant variables (`{{NAME}}`) resolved in the environment
  (`Pipelines.TenantVars`). Each of the rule's conditions is then one of
  yes, no or cannot tell:

    * what the call goes to: the URL's host as `Landscape.Matcher` gives
      it to a system, or the unnamed host; cannot tell when the host does
      not resolve. A rule on an API never matches a step: a step's call
      goes out through the forward side;
    * `method`, `path`, `url`, `port` and `client` (the step's
      `as_client_id`) are evaluated with `Alternera.Matching`. A path with
      a `${…}` part is tried with two different values in it: the same
      answer both times is the answer, else cannot tell, and both no is
      no only when the text before the first `${` cannot begin the
      rule's path;
    * `header`, `headers`, `query`, `protocol` and `client_ip` are only
      known when the call is made: cannot tell.

  A step matches when every condition is yes, does not when one is no.

  ## The marks

  A rule is touched when a step it watched before (yes or cannot tell) is
  changed or removed, or its pipeline leaves. Then:

    * `:no_call` ("Will match no call"): it matched a step for certain
      before and matches none after;
    * `:keeps` ("Keeps matching"): a step matches it for certain after;
    * `:cannot_tell`: anything else, said as it is rather than guessed;
    * `:raises_differently`: a Raise an alert step the release changes or
      removes. It is part of the release; nothing to do.

  A rule on all of a pipeline's calls is touched only when the pipeline
  leaves (`:no_call`) or what it matches changes (`:cannot_tell`: the
  calls it takes part in are the requests it matches).
  """

  require Logger

  alias Alternera.Alerts.Settings
  alias Alternera.Landscape.{Matcher, Systems}
  alias Alternera.Matching
  alias Alternera.Matching.{Conditions, PathTemplate}
  alias Alternera.Pipelines.{Releases, TenantVars}

  @evaluated ~w(method path url port client)
  @placeholders ["a1", "zz9"]

  @type mark :: :no_call | :keeps | :cannot_tell | :raises_differently
  @type finding :: %{
          id: String.t(),
          kind: :own | :step,
          rule: struct() | nil,
          name: String.t(),
          pipeline_id: String.t(),
          pipeline_name: String.t(),
          mark: mark(),
          now: String.t(),
          after: String.t(),
          steps: [String.t()],
          also_watch: %{conditions: [map()], label: String.t()} | nil
        }
  @type t :: %{findings: [finding()], untouched: non_neg_integer()}

  @doc """
  The check of a ready release against the rules of `environment_id` (nil
  for Live): what is served there now (`before`, a `Releases.served/2`
  side) against what the release serves. `{:ok, t()}` or `{:error,
  message}` (logged).
  """
  @spec for_release(String.t(), struct(), String.t() | nil, term()) ::
          {:ok, t()} | {:error, String.t()}
  def for_release(tenant_id, release, environment_id, before \\ :live) do
    with {:ok, old, _} <- served(tenant_id, before),
         {:ok, new, _} <- served(tenant_id, release),
         {:ok, rules} <- rules(tenant_id) do
      {:ok, check(tenant_id, environment_id, old, new, rules)}
    end
  end

  @doc """
  The checks of several ready releases in several environments at once,
  each side read once: `targets` are `{key, environment_id, before}` (the
  environment's key on the page, its id or nil for Live, and what it
  serves now as a `Releases.served/2` side). `%{{release_id, key} =>
  t()}`; a release or a side that cannot be read is left out (logged).
  """
  @spec for_releases(String.t(), [struct()], [{term(), String.t() | nil, term()}]) :: %{
          {String.t(), term()} => t()
        }
  def for_releases(_tenant_id, [], _targets), do: %{}

  def for_releases(tenant_id, releases, targets) do
    case rules(tenant_id) do
      {:ok, []} ->
        %{}

      {:ok, rules} ->
        befores =
          targets
          |> Enum.map(&elem(&1, 2))
          |> Enum.uniq()
          |> Map.new(&{&1, served(tenant_id, &1)})

        for release <- releases,
            {:ok, new, _} <- [served(tenant_id, release)],
            {key, environment_id, before} <- targets,
            {:ok, old, _} <- [befores[before]],
            into: %{},
            do: {{release.id, key}, check(tenant_id, environment_id, old, new, rules)}

      {:error, _logged} ->
        %{}
    end
  end

  @doc """
  The check of two served sides against the rules in Live, for the
  comparison: nil when the rules cannot be read (logged) or there are none.
  """
  @spec compare(String.t(), [map()], [map()]) :: t() | nil
  def compare(tenant_id, old, new) do
    case rules(tenant_id) do
      {:ok, []} -> nil
      {:ok, rules} -> check(tenant_id, nil, old, new, rules)
      {:error, _logged} -> nil
    end
  end

  defp served(tenant_id, side) do
    case Releases.served(tenant_id, side) do
      {:ok, pipelines, unreadable} -> {:ok, pipelines, unreadable}
      :error -> {:error, "the pipelines could not be read"}
    end
  end

  defp rules(tenant_id) do
    case Settings.own_rules(tenant_id, Alternera.SystemActor.new()) do
      {:ok, rules} -> {:ok, rules}
      {:error, _logged} -> {:error, "the alert rules could not be read"}
    end
  end

  @doc """
  The check of the pipelines `old` against `new` (served sides) for the
  `rules` (own rules of the tenant) that watch `environment_id`.
  """
  @spec check(String.t(), String.t() | nil, [map()], [map()], [struct()]) :: t()
  def check(tenant_id, environment_id, old, new, rules) do
    before = Map.new(old, &{to_string(&1.id), &1})
    now = Map.new(new, &{to_string(&1.id), &1})

    changed =
      for {id, pipeline} <- before,
          Map.get(now, id) != pipeline and not same_revision?(pipeline, Map.get(now, id)),
          into: %{},
          do: {id, {pipeline, Map.get(now, id)}}

    about =
      Enum.filter(rules, fn rule ->
        rule.enabled and rule.environment_id == environment_id and
          Map.has_key?(changed, pipeline_of(rule))
      end)

    context = context(tenant_id, environment_id, about)

    own =
      for rule <- about,
          finding = own_finding(rule, changed[pipeline_of(rule)], context),
          do: finding

    steps = Enum.flat_map(changed, fn {_id, pair} -> raise_findings(pair) end)

    %{findings: own ++ steps, untouched: length(about) - length(own)}
  end

  defp same_revision?(%{revision: r}, %{revision: r}) when not is_nil(r), do: true
  defp same_revision?(_old, _new), do: false

  @doc "The pipeline a rule is about: the one that made its calls, or the one its scope names."
  @spec pipeline_of(struct()) :: String.t() | nil
  def pipeline_of(%{scope: :pipeline, ref: ref}), do: ref
  def pipeline_of(%{made_by: id}) when is_binary(id), do: id
  def pipeline_of(_rule), do: nil

  @doc """
  How many touched rules ask for a look: those that will match no call or
  that the check cannot tell about.
  """
  @spec needing_a_look(t()) :: non_neg_integer()
  def needing_a_look(%{findings: findings}),
    do: Enum.count(findings, &(&1.kind == :own and &1.mark in [:no_call, :cannot_tell]))

  @doc """
  Each step id of `pipeline_id` that a finding's rule watches, with how
  many rules watch it: for the comparison's "N rules watch this".
  """
  @spec watchers(t(), String.t()) :: %{String.t() => pos_integer()}
  def watchers(%{findings: findings}, pipeline_id) do
    findings
    |> Enum.filter(&(&1.kind == :own and &1.pipeline_id == pipeline_id))
    |> Enum.flat_map(& &1.steps)
    |> Enum.frequencies()
  end

  # ── context ─────────────────────────────────────────────────────────

  defp context(_tenant_id, _environment_id, []), do: %{matcher: nil, vars: nil}

  defp context(tenant_id, environment_id, _rules) do
    matcher =
      case Systems.list(tenant_id, Alternera.SystemActor.new()) do
        {:ok, systems} ->
          Systems.matcher_of(systems)

        {:error, error} ->
          Logger.error(
            "Release check: reading the systems of #{tenant_id} failed: #{inspect(error)}"
          )

          nil
      end

    %{matcher: matcher, vars: TenantVars.scope(tenant_id, environment_id)}
  end

  # ── one own rule ────────────────────────────────────────────────────

  defp own_finding(%{scope: :pipeline} = rule, {old, nil}, _context),
    do:
      finding(
        rule,
        old,
        :no_call,
        "Every call of the pipeline",
        "The release no longer has the pipeline",
        [],
        nil
      )

  defp own_finding(%{scope: :pipeline} = rule, {old, new}, _context) do
    if old.host_pattern != new.host_pattern or (old.conditions || []) != (new.conditions || []),
      do:
        finding(
          rule,
          old,
          :cannot_tell,
          "Every call of the pipeline",
          "What the pipeline matches changes",
          [],
          nil
        )
  end

  defp own_finding(rule, {old, new}, context) do
    old_steps = calls(old, context)
    before = Enum.map(old_steps, &{&1, match(rule, &1, context)})
    watched = for {step, verdict} <- before, verdict != :no, do: step

    new_steps = if new, do: calls(new, context), else: []
    new_by_id = Map.new(new_steps, &{&1.id, &1})
    touched = Enum.filter(watched, &(Map.get(new_by_id, &1.id) != &1))
    applied_after = if new, do: applied(rule, new, context), else: :no

    cond do
      watched == [] ->
        nil

      is_nil(new) ->
        finding(
          rule,
          old,
          mark_gone(before),
          describe(hd(watched)),
          "The release no longer has the pipeline",
          ids(watched),
          nil
        )

      touched == [] ->
        nil

      true ->
        after_verdicts = [applied_after | Enum.map(new_steps, &match(rule, &1, context))]
        step = hd(touched)
        moved = Map.get(new_by_id, step.id)
        mark = mark(before, after_verdicts)

        finding(
          rule,
          old,
          mark,
          describe(step),
          after_text(moved, mark),
          ids(watched),
          if(mark == :no_call and moved, do: also_watch(rule, moved, context))
        )
    end
  end

  defp mark_gone(before),
    do: if(Enum.any?(before, &(elem(&1, 1) == :yes)), do: :no_call, else: :cannot_tell)

  defp mark(before, after_verdicts) do
    cond do
      :yes in after_verdicts -> :keeps
      :maybe in after_verdicts -> :cannot_tell
      Enum.any?(before, &(elem(&1, 1) == :yes)) -> :no_call
      true -> :cannot_tell
    end
  end

  defp after_text(nil, _mark), do: "The step is removed"
  defp after_text(step, _mark), do: "The step calls " <> call_text(step)

  defp ids(steps), do: Enum.map(steps, & &1.id)

  defp finding(rule, pipeline, mark, now, after_text, steps, also) do
    %{
      id: rule.id,
      kind: :own,
      rule: rule,
      name: rule.name,
      pipeline_id: to_string(pipeline.id),
      pipeline_name: pipeline.name,
      mark: mark,
      now: now,
      after: after_text,
      steps: steps,
      also_watch: also
    }
  end

  defp describe(step), do: "The step #{step.id}: " <> call_text(step)
  defp call_text(step), do: "#{step.method} #{step.path_text}"

  # The calls a pipeline is applied to count as its own (`made_by` reads
  # the pipelines applied as well as the one whose step made a call): a
  # pipeline that matches requests to the rule's system keeps them coming
  # whatever its steps do. Which of them its conditions take is not known
  # here, so at best cannot tell; no when its host is none of the rule's.
  defp applied(_rule, %{private: true}, _context), do: :no
  defp applied(_rule, %{host_pattern: pattern}, _context) when pattern in [nil, ""], do: :no
  defp applied(%{scope: scope}, _pipeline, _context) when scope in [:api, :client], do: :maybe

  defp applied(rule, %{host_pattern: pattern}, context) do
    if String.contains?(pattern, ["*", "?", "["]) or String.starts_with?(pattern, "~") do
      :maybe
    else
      {host, port} = host_port(pattern) || {nil, nil}

      case target(rule, %{host: host, port: port, client: nil}, context) do
        :no -> :no
        _yes_or_maybe -> :maybe
      end
    end
  end

  # ── a pipeline's calls ──────────────────────────────────────────────

  @doc false
  # Every Request step of a pipeline, as the check reads its call.
  def calls(pipeline, context) do
    pipeline
    |> steps()
    |> Enum.filter(&(&1["plugin"] == "request"))
    |> Enum.map(&call(&1, context))
  end

  defp call(step, context) do
    settings = step["settings"] || %{}
    raw = to_string(settings["url"] || "")
    url = resolved(raw, context.vars)
    {authority, path, query} = split_url(url || raw)
    host_port = if url, do: host_port(authority)

    %{
      id: to_string(step["id"]),
      step: step,
      method:
        settings["method"]
        |> to_string()
        |> String.upcase()
        |> then(&if(&1 == "", do: "GET", else: &1)),
      url: url,
      host: host_port && elem(host_port, 0),
      port: host_port && elem(host_port, 1),
      scheme: url && URI.parse(url).scheme,
      path: path,
      path_text: if(query == "", do: path, else: path <> "?" <> query),
      client: settings["as_client_id"]
    }
  end

  defp resolved(raw, vars) do
    case TenantVars.resolve(raw, vars, allow_secret?: false) do
      {:ok, url} -> url
      {:error, _not_defined} -> nil
    end
  end

  defp split_url(url) do
    rest =
      case String.split(url, "://", parts: 2) do
        [_scheme, rest] -> rest
        [rest] -> rest
      end

    {authority, path_query} =
      case :binary.match(rest, "/") do
        {i, _} -> {binary_part(rest, 0, i), binary_part(rest, i, byte_size(rest) - i)}
        :nomatch -> {rest, "/"}
      end

    case String.split(path_query, "?", parts: 2) do
      [path] -> {authority, path, ""}
      [path, query] -> {authority, path, query}
    end
  end

  defp host_port(authority) do
    if String.contains?(authority, ["{{", "${"]) do
      nil
    else
      case String.split(authority, ":", parts: 2) do
        [host] ->
          {String.downcase(host), nil}

        [host, port] ->
          {String.downcase(host),
           Integer.parse(port) |> then(&if(match?({_, ""}, &1), do: elem(&1, 0)))}
      end
    end
  end

  @doc false
  # Every step of a pipeline, nested ones included.
  def steps(pipeline) do
    [:before, :implementation, :after, :on_error]
    |> Enum.flat_map(&(Map.get(pipeline, &1) || []))
    |> Enum.flat_map(&flatten/1)
  end

  defp flatten(%{} = step) do
    nested =
      step
      |> Map.values()
      |> Enum.flat_map(fn
        list when is_list(list) -> Enum.flat_map(list, &flatten/1)
        %{} = map -> flatten(map)
        _ -> []
      end)

    if Map.has_key?(step, "plugin"), do: [step | nested], else: nested
  end

  defp flatten(_other), do: []

  # ── matching a rule against a call ──────────────────────────────────

  @doc false
  # :yes, :no or :maybe (cannot tell).
  def match(rule, call, context) do
    [
      target(rule, call, context)
      | Enum.map(Matching.conditions(rule.conditions || []), &condition(&1, call))
    ]
    |> Enum.reduce(:yes, fn
      :no, _acc -> :no
      _verdict, :no -> :no
      :maybe, _acc -> :maybe
      :yes, acc -> acc
    end)
  end

  defp target(%{scope: :all}, _call, _context), do: :yes
  defp target(%{scope: :api}, _call, _context), do: :no
  defp target(%{scope: :client, ref: ref}, call, _context), do: yes_no(call.client == ref)
  defp target(_rule, %{host: nil}, _context), do: :maybe
  defp target(_rule, _call, %{matcher: nil}), do: :maybe

  defp target(%{scope: :system, system_id: id}, call, context),
    do: yes_no(Matcher.system_for(context.matcher, call.host, call.port) == id)

  defp target(%{scope: :host, ref: ref}, call, context),
    do:
      yes_no(
        call.host == ref and is_nil(Matcher.system_for(context.matcher, call.host, call.port))
      )

  defp target(_rule, _call, _context), do: :maybe

  defp yes_no(true), do: :yes
  defp yes_no(false), do: :no

  defp condition(%{"type" => type} = condition, call) when type in @evaluated do
    cond do
      type in ["url", "port"] and is_nil(call.url) -> :maybe
      type in ["path", "url"] and dynamic?(call.path) -> dynamic(condition, call)
      true -> yes_no(Matching.all?([condition], request(call, call.path)))
    end
  end

  defp condition(_condition, _call), do: :maybe

  defp dynamic?(path), do: String.contains?(path, "${")

  defp dynamic(condition, call) do
    answers =
      for value <- @placeholders do
        path = Regex.replace(~r/\$\{[^}]*\}/, call.path, value)
        Matching.all?([condition], request(call, path))
      end

    case answers do
      [true, true] ->
        :yes

      [false, false] ->
        if(Conditions.negated?(condition),
          do: :maybe,
          else: prefix_rules_out(condition, call.path)
        )

      _differ ->
        :maybe
    end
  end

  # No for certain only when the text before the first `${` cannot begin
  # what the condition's path matches.
  defp prefix_rules_out(%{"type" => "path"} = condition, path) do
    prefix = path |> String.split("${", parts: 2) |> hd()

    case literal(condition) do
      nil ->
        :maybe

      literal ->
        if String.starts_with?(literal, prefix) or String.starts_with?(prefix, literal),
          do: :maybe,
          else: :no
    end
  end

  defp prefix_rules_out(_condition, _path), do: :maybe

  defp literal(condition) do
    pattern = condition["pattern"] || condition["value"]

    case Conditions.canonical_operator("path", condition["operator"]) do
      op when op in ["equals", "equals_with_query", "starts_with"] and is_binary(pattern) ->
        pattern

      "template" ->
        case PathTemplate.literal_prefix(pattern) do
          prefix when is_binary(prefix) -> "/" <> prefix
          _none -> nil
        end

      _other ->
        nil
    end
  end

  defp request(call, path) do
    url = call.url && String.replace(call.url, call.path, path, global: false)

    %{
      method: call.method,
      path: path,
      query_string: "",
      host: call.host,
      port: call.port,
      scheme: call.scheme,
      url: url,
      headers: %{},
      auth_info: %{client_id: call.client}
    }
  end

  # ── Also watch ──────────────────────────────────────────────────────

  @doc """
  The rule's conditions changed so that it matches the call `step` makes
  as well as what it matched before, with the words for the button; nil
  when no change of its method or path does that for certain.
  """
  def also_watch(rule, step, context) do
    conditions = Matching.conditions(rule.conditions || [])

    changed =
      Enum.map(conditions, fn
        %{"type" => "method", "value" => value} = c ->
          methods = List.wrap(value)

          if step.method in Enum.map(methods, &String.upcase/1),
            do: c,
            else: Map.put(c, "value", methods ++ [step.method])

        %{"type" => "path"} = c ->
          widen_path(c, step)

        c ->
          c
      end)

    with false <- Enum.any?(changed, &is_nil/1),
         true <- changed != conditions,
         :yes <- match(%{rule | conditions: changed}, step, context) do
      %{conditions: changed, label: also_label(conditions, changed, step)}
    else
      _no -> nil
    end
  end

  defp widen_path(condition, step) do
    if Matching.all?([condition], request(step, step.path)) do
      condition
    else
      with false <- Conditions.negated?(condition),
           false <- dynamic?(step.path),
           old when is_binary(old) <- path_regex(condition) do
        %{
          "type" => "path",
          "operator" => "regex",
          "pattern" => "^(?:#{old}|#{Regex.escape(step.path)})$"
        }
      else
        _cannot -> nil
      end
    end
  end

  # The regex a path condition means, without anchors; nil for an
  # operator it cannot be written for.
  defp path_regex(condition) do
    pattern = condition["pattern"] || condition["value"]

    case Conditions.canonical_operator("path", condition["operator"]) do
      op when op in ["equals", "equals_with_query"] and is_binary(pattern) ->
        pattern |> String.split("?") |> hd() |> Regex.escape()

      "starts_with" when is_binary(pattern) ->
        Regex.escape(pattern) <> ".*"

      "template" when is_binary(pattern) ->
        ~r/\{[^}]*\}/
        |> Regex.split(pattern, include_captures: true)
        |> Enum.map_join(fn part ->
          if String.starts_with?(part, "{"), do: "[^/]+", else: Regex.escape(part)
        end)

      "regex" when is_binary(pattern) ->
        "(?:" <> (pattern |> String.trim_leading("^") |> String.trim_trailing("$")) <> ")"

      _other ->
        nil
    end
  end

  defp also_label(old, new, step) do
    path_changed? =
      Enum.zip(old, new) |> Enum.any?(fn {a, b} -> a["type"] == "path" and a != b end)

    if path_changed?, do: "Also watch #{step.path}", else: "Also watch #{step.method}"
  end

  # ── Raise an alert steps ────────────────────────────────────────────

  defp raise_findings({old, new}) do
    new_steps = if new, do: Map.new(raisers(new), &{&1["id"], &1}), else: %{}

    for step <- raisers(old), Map.get(new_steps, step["id"]) != step do
      moved = Map.get(new_steps, step["id"])

      %{
        id: "#{old.id}:#{step["id"]}",
        kind: :step,
        rule: nil,
        name: (step["settings"] || %{})["title"] || step["id"],
        pipeline_id: to_string(old.id),
        pipeline_name: old.name,
        mark: :raises_differently,
        now: "The step #{step["id"]}: " <> raise_text(step),
        after: if(moved, do: raise_change(step, moved), else: "The step is removed"),
        steps: [to_string(step["id"])],
        also_watch: nil
      }
    end
  end

  defp raisers(pipeline),
    do:
      pipeline
      |> steps()
      |> Enum.filter(
        &(&1["plugin"] == "raise_alert" and (&1["settings"] || %{})["action"] != "end")
      )

  defp raise_text(step) do
    settings = step["settings"] || %{}

    "raises \"#{settings["title"]}\"" <>
      if(settings["closes_when"], do: ", closes #{settings["closes_when"]}", else: "")
  end

  defp raise_change(old, new) do
    a = old["settings"] || %{}
    b = new["settings"] || %{}

    case for key <- Enum.uniq(Map.keys(a) ++ Map.keys(b)),
             a[key] != b[key],
             is_binary(a[key] || ""),
             is_binary(b[key] || ""),
             do: key do
      [] ->
        "The step changes"

      keys ->
        Enum.map_join(
          keys,
          "; ",
          &"#{String.replace(&1, "_", " ")}: #{a[&1] || "none"} → #{b[&1] || "none"}"
        )
    end
  end

  # ── rules that match nothing now ───────────────────────────────────

  @doc """
  The own rules about a pipeline's calls (`made_by`) that no step of the
  pipeline, as Live serves it, matches for certain, each with why:
  `%{rule_id => text}`. A rule watching another environment is not judged
  here, and a rule the check cannot tell about is left out: only a certain
  "matches no call" is said.
  """
  @spec matching_nothing(String.t() | nil, [struct()]) :: %{String.t() => String.t()}
  def matching_nothing(nil, _rules), do: %{}

  def matching_nothing(tenant_id, rules) do
    rules =
      Enum.filter(
        rules,
        &(is_binary(&1.made_by) and &1.scope != :pipeline and is_nil(&1.environment_id))
      )

    with [_ | _] <- rules,
         {:ok, live, _} <- served(tenant_id, :live) do
      by_id = Map.new(live, &{to_string(&1.id), &1})
      context = context(tenant_id, nil, rules)

      for rule <- rules,
          text = nothing_text(rule, Map.get(by_id, rule.made_by), context),
          into: %{},
          do: {rule.id, text}
    else
      _none -> %{}
    end
  end

  defp nothing_text(_rule, nil, _context), do: "Its pipeline is not live."

  defp nothing_text(rule, pipeline, context) do
    verdicts = [
      applied(rule, pipeline, context)
      | pipeline |> calls(context) |> Enum.map(&match(rule, &1, context))
    ]

    if Enum.all?(verdicts, &(&1 == :no)),
      do: "No step of #{pipeline.name} makes these calls as Live runs it now."
  end
end
