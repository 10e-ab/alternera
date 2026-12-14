defmodule AlterneraWeb.AlertRuleDraft do
  @moduledoc """
  An own alert rule (`Alerts.OwnRule`) as a form edits it: a map of string
  keys and string values, its conditions keyed by the condition editor's
  keys (`ConditionEditor`). Configure alerts (`AlertRulesLive`) and the
  Alerts view of a pipeline or a system (`AlertsHere`) edit the same record
  through it, so a rule made in one is the rule shown in the other.

  `"to"` is what the calls go to or come from, as one value: `"all"` or
  `"<scope>:<ref>"` (`to_value/1`); `"made_by"` a pipeline's id, or `""`
  for calls made by any; `"environment"` the id of the environment whose
  traffic it watches, or `""` for Live.
  """

  alias Alternera.Alerts.{OwnRule, Rules}
  alias AlterneraWeb.Components.ConditionEditor

  # The editor's match types an own rule may use (`OwnRule.condition_types/0`).
  @condition_types Enum.filter(
                     ConditionEditor.match_types(header_type: "header"),
                     fn {_label, type} -> type in OwnRule.condition_types() end
                   )

  @answers [
    {"status", "are answered with status"},
    {"4xx", "are answered 4xx"},
    {"5xx", "are answered 5xx"},
    {"refused", "are refused"},
    {"slower", "take longer than"},
    {"any", "are made at all"}
  ]

  @doc "The condition types the editor offers an own rule, `{label, type}`."
  def condition_types, do: @condition_types

  @doc "What counts against a call, `{value, words}`."
  def answers, do: @answers

  @doc "A new rule's draft, `given` over the defaults."
  def new(given \\ %{}) do
    %{
      "name" => "",
      "environment" => "",
      "to" => "all",
      "made_by" => "",
      "conditions" => %{},
      "compare" => "more",
      "amount" => "3",
      "unit" => "calls",
      "answer" => "5xx",
      "status" => "",
      "slower_ms" => "",
      "window" => "10",
      "over_after" => "30",
      "text" => "",
      "urgency" => "normal",
      "quiet_on" => false,
      "quiet_from" => "22:00",
      "quiet_to" => "07:00"
    }
    |> Map.merge(tell(Rules.default_tell()))
    |> Map.merge(given)
  end

  @doc "A saved rule's draft."
  def of(rule) do
    %{
      "name" => rule.name,
      "environment" => rule.environment_id || "",
      "to" => to_value(rule),
      "made_by" => rule.made_by || "",
      "conditions" =>
        rule.conditions |> Enum.with_index() |> Map.new(fn {c, i} -> {to_string(i), c} end),
      "compare" => to_string(rule.compare),
      "amount" => to_string(rule.amount),
      "unit" => to_string(rule.unit),
      "answer" => to_string(rule.answer),
      "status" => to_string(rule.status || ""),
      "slower_ms" => to_string(rule.slower_ms || ""),
      "window" => to_string(rule.window),
      "over_after" => to_string(rule.over_after),
      "text" => rule.text || "",
      "urgency" => to_string(rule.urgency),
      "quiet_on" => not is_nil(rule.quiet_from),
      "quiet_from" => rule.quiet_from || "22:00",
      "quiet_to" => rule.quiet_to || "07:00"
    }
    |> Map.merge(tell(Map.merge(Rules.default_tell(), rule.tell)))
  end

  @doc "Who is told, as the draft keeps it: a flag per part, and `also`."
  def tell(tell) do
    tell = Map.merge(Rules.default_tell(), tell || %{})

    %{
      "tell" => Map.new(~w(decides looks_after is_told mail), &{&1, tell[&1] != false}),
      "also" => tell["also"] || []
    }
  end

  @doc """
  The form's params over the draft: `rule[...]` for the fields, `tell[...]`
  checkboxes, `quiet[...]`, `also_add`.
  """
  def from_params(draft, params) do
    draft
    |> with_fields(params["rule"])
    |> with_tell(params["tell"])
    |> with_quiet(params["quiet"])
    |> with_also(params["also_add"])
  end

  defp with_fields(draft, fields) when fields in [nil, %{}], do: draft
  defp with_fields(%{"settings" => _} = draft, fields), do: Map.put(draft, "settings", fields)
  defp with_fields(draft, fields), do: Map.merge(draft, fields)

  defp with_tell(draft, nil), do: draft

  defp with_tell(draft, tell),
    do:
      Map.put(
        draft,
        "tell",
        Map.new(~w(decides looks_after is_told mail), &{&1, tell[&1] == "true"})
      )

  defp with_quiet(draft, nil), do: draft

  defp with_quiet(draft, quiet) do
    Map.merge(draft, %{
      "quiet_on" => quiet["on"] == "true",
      "quiet_from" => quiet["from"] || draft["quiet_from"],
      "quiet_to" => quiet["to"] || draft["quiet_to"]
    })
  end

  defp with_also(draft, id) when is_binary(id) and id != "",
    do: Map.update(draft, "also", [id], &Enum.uniq(&1 ++ [id]))

  defp with_also(draft, _id), do: draft

  @doc "The draft's `tell` as the rule keeps it."
  def tell_of(draft), do: Map.put(draft["tell"], "also", draft["also"] || [])

  @doc "The draft with `fun` applied to its conditions."
  def update_conditions(%{"conditions" => conditions} = draft, fun),
    do: Map.put(draft, "conditions", fun.(conditions))

  @doc "A condition of type `type` added, at the next key."
  def add_condition(draft, type) do
    key =
      draft["conditions"]
      |> Map.keys()
      |> Enum.map(&ConditionEditor.key_number/1)
      |> Enum.max(fn -> -1 end)

    update_conditions(
      draft,
      &Map.put(&1, to_string(key + 1), ConditionEditor.default_condition(type))
    )
  end

  @doc "One field of the condition at `key` set."
  def put_condition(draft, key, field, value) do
    update_conditions(draft, fn conditions ->
      case conditions do
        %{^key => condition} -> Map.put(conditions, key, Map.put(condition, field, value))
        _other -> conditions
      end
    end)
  end

  @doc "The draft's conditions in the order the editor shows them."
  def conditions(draft) do
    (draft["conditions"] || %{})
    |> Enum.sort_by(fn {key, _condition} -> {ConditionEditor.key_number(key), key} end)
    |> Enum.map(&elem(&1, 1))
  end

  @doc """
  The rule's attributes from the draft; `names` names each `"to"` value
  (`ref_name`). A rule on a pipeline's calls has no `made_by`.
  """
  def attrs(draft, names) do
    scope = scope_attrs(draft["to"], names)

    %{name: draft["name"], environment_id: blank(draft["environment"])}
    |> Map.merge(scope)
    |> Map.merge(%{
      made_by: if(scope.scope != :pipeline, do: blank(draft["made_by"])),
      conditions: conditions(draft),
      compare: draft["compare"],
      amount: int(draft["amount"]),
      unit: draft["unit"],
      answer: draft["answer"],
      status: if(draft["answer"] == "status", do: int(draft["status"])),
      slower_ms: if(draft["answer"] == "slower", do: int(draft["slower_ms"])),
      window: int(draft["window"]),
      over_after: int(draft["over_after"]),
      text: blank(draft["text"]),
      tell: tell_of(draft),
      urgency: draft["urgency"],
      quiet_from: if(draft["quiet_on"], do: draft["quiet_from"]),
      quiet_to: if(draft["quiet_on"], do: draft["quiet_to"])
    })
  end

  @doc "What a rule's calls go to or come from, as one value: `all`, or `<scope>:<ref>`."
  def to_value(%{scope: :system, system_id: id}), do: "system:" <> id

  def to_value(%{scope: scope, ref: ref}) when scope in [:host, :api, :client, :pipeline],
    do: "#{scope}:#{ref}"

  def to_value(_rule), do: "all"

  @doc "The scope's attributes of a `\"to\"` value."
  def scope_attrs("system:" <> id, _names),
    do: %{scope: :system, system_id: id, ref: nil, ref_name: nil}

  def scope_attrs(value, names) when is_binary(value) do
    case String.split(value, ":", parts: 2) do
      [kind, ref] when kind in ~w(host api client pipeline) ->
        %{
          scope: String.to_existing_atom(kind),
          system_id: nil,
          ref: ref,
          ref_name: Map.get(names, value, ref)
        }

      _all ->
        %{scope: :all, system_id: nil, ref: nil, ref_name: nil}
    end
  end

  def scope_attrs(_value, _names), do: %{scope: :all, system_id: nil, ref: nil, ref_name: nil}

  @doc """
  The draft as the preview counts it (`Alerts.Preview.own/4`), or what is
  missing for it to count.
  """
  def preview_rule(draft, names) do
    attrs = attrs(draft, names)

    cond do
      is_nil(attrs.amount) ->
        {:error, "Give a whole number of calls or a percent."}

      is_nil(attrs.window) or attrs.window not in 1..60 ->
        {:error, "Count over 1 to 60 minutes."}

      is_nil(attrs.over_after) ->
        {:error, "Say after how many quiet minutes it is over."}

      attrs.answer == "status" and is_nil(attrs.status) ->
        {:error, "Say which status counts."}

      attrs.answer == "slower" and is_nil(attrs.slower_ms) ->
        {:error, "Say how many milliseconds is too slow."}

      true ->
        {:ok,
         Map.merge(attrs, %{
           compare: String.to_existing_atom(attrs.compare),
           unit: String.to_existing_atom(attrs.unit),
           answer: String.to_existing_atom(attrs.answer)
         })}
    end
  end

  @doc false
  def blank(nil), do: nil
  def blank(text), do: if(String.trim(text) == "", do: nil, else: String.trim(text))

  @doc false
  def int(nil), do: nil

  def int(text) do
    case Integer.parse(String.trim(to_string(text))) do
      {n, ""} -> n
      _ -> nil
    end
  end
end
