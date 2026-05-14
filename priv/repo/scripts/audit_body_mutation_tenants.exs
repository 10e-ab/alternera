#
# Audit tenants whose routing rules still contain body-mutating
# transformations retired by feature 024 / FR-027.
#
# Run BEFORE removing the legacy `:parse_reserialize` path. Any tenant
# returned by this script needs to migrate its rules off the retired ops
# (see `docs/BODY_MUTATION_DEPRECATION.md`).
#
# Retired ops (matched by JSONB-as-text LIKE):
#   - body.replace / body.append / body.prepend / body.regex_replace
#   - body.json_set / body.json_remove / body.json_merge
#   - xml_set / xml_remove / xml_add_element / xml_set_attribute
#   - type="body" + action in {replace, append, prepend, regex_replace}
#
# The dotted patterns appear in transformations stored as
# `%{"type" => "body.replace", ...}`; the action-form appears as
# `%{"type" => "body", "action" => "replace", ...}`. Both are checked
# in `request_transformations` AND `response_transformations`.
#
# Usage:
#
#     mix run priv/repo/scripts/audit_body_mutation_tenants.exs
#
# Idempotent and read-only.
#

require Logger

alias ReactiveProxy.Repo

# Retired body-mutating type tokens (stored under transformations[*].type).
dotted_types = ~w(
  body.replace
  body.append
  body.prepend
  body.regex_replace
  body.json_set
  body.json_remove
  body.json_merge
  xml_set
  xml_remove
  xml_add_element
  xml_set_attribute
)

# Retired body+action combinations. A rule is body-mutating if it contains
# `%{"type" => "body", "action" => "replace" | "append" | "prepend" | "regex_replace"}`.
# JSONB text representation places the keys in alphabetical order in
# Postgres (`action` before `type`), but we don't rely on ordering — we
# require both `"type":"body"` and the action token to appear in the same
# transformations column, then refine with a per-row check below.
body_actions = ~w(replace append prepend regex_replace)

# Build a single SQL LIKE-ANY pattern array for the dotted types. Each
# pattern targets the `"type":"<token>"` slot inside a JSONB-encoded
# transformation object.
dotted_patterns =
  Enum.map(dotted_types, fn t -> ~s(%"type":"#{t}"%) end)

# For the body+action case, match on the action substring; we further
# verify the row actually contains a body-typed transformation with that
# action in Elixir below (avoids false positives where action and type
# live in different array elements).
action_patterns =
  Enum.map(body_actions, fn a -> ~s(%"action":"#{a}"%) end)

# Run the SQL. We cast each JSONB column to text and check both columns
# against the dotted patterns; we then ALSO surface any rule whose JSONB
# text mentions one of the retired actions, and refine those in Elixir.
sql = """
SELECT id, tenant_id, name,
       request_transformations::text  AS req_text,
       response_transformations::text AS resp_text
FROM   routing_rules
WHERE  request_transformations::text  LIKE ANY ($1)
   OR  response_transformations::text LIKE ANY ($1)
   OR  request_transformations::text  LIKE ANY ($2)
   OR  response_transformations::text LIKE ANY ($2)
"""

%{rows: rows} =
  Repo.query!(sql, [dotted_patterns ++ ["%__never_match__%"], action_patterns ++ ["%__never_match__%"]])

# In Elixir, refine the body+action matches: a rule is offending only if
# at least one transformation map has BOTH "type" => "body" and a retired
# "action". Dotted-type hits and xml_* hits are already definitive.
defmodule Audit do
  def offending_kind(transformations, dotted_set, body_action_set) do
    Enum.find_value(transformations || [], fn t ->
      type = Map.get(t, "type") || Map.get(t, :type)
      action = Map.get(t, "action") || Map.get(t, :action)

      cond do
        is_binary(type) and MapSet.member?(dotted_set, type) ->
          {:dotted, type}

        type == "body" and is_binary(action) and MapSet.member?(body_action_set, action) ->
          {:body_action, action}

        true ->
          nil
      end
    end)
  end

  def decode_array(nil), do: []
  def decode_array(text) when is_binary(text) do
    case Jason.decode(text) do
      {:ok, list} when is_list(list) -> list
      _ -> []
    end
  end
end

dotted_set = MapSet.new(dotted_types)
body_action_set = MapSet.new(body_actions)

offenders =
  Enum.reduce(rows, %{}, fn [rule_id, tenant_id, name, req_text, resp_text], acc ->
    req = Audit.decode_array(req_text)
    resp = Audit.decode_array(resp_text)

    req_hit = Audit.offending_kind(req, dotted_set, body_action_set)
    resp_hit = Audit.offending_kind(resp, dotted_set, body_action_set)

    hits =
      []
      |> then(fn xs -> if req_hit, do: [{:request, req_hit} | xs], else: xs end)
      |> then(fn xs -> if resp_hit, do: [{:response, resp_hit} | xs], else: xs end)

    if hits == [] do
      acc
    else
      Map.update(acc, tenant_id, [{rule_id, name, hits}], fn existing ->
        [{rule_id, name, hits} | existing]
      end)
    end
  end)

IO.puts("[audit] feature 024 body-mutation tenant audit")
IO.puts("[audit] scanned #{length(rows)} candidate rule(s)")
IO.puts("[audit] offending tenants: #{map_size(offenders)}")
IO.puts("")

if map_size(offenders) == 0 do
  IO.puts("[audit] no migration needed — safe to proceed with Phase E deletions.")
else
  Enum.each(offenders, fn {tenant_id, rules} ->
    IO.puts("tenant #{tenant_id}:")

    Enum.each(rules, fn {rule_id, name, hits} ->
      hits_str =
        Enum.map(hits, fn {side, kind} -> "#{side}=#{inspect(kind)}" end)
        |> Enum.join(", ")

      IO.puts("  rule #{rule_id} (#{name}): #{hits_str}")
    end)
  end)

  IO.puts("")
  IO.puts("[audit] migrate each offending rule per docs/BODY_MUTATION_DEPRECATION.md")
  IO.puts("[audit] before deleting the legacy parse-reserialize path (Phase E block 3).")
end
