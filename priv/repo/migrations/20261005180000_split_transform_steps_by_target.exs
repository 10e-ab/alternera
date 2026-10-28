defmodule AlterneraProxy.Repo.Migrations.SplitTransformStepsByTarget do
  @moduledoc """
  Replaces the Request Transform and Response Transform plugins, split by
  direction, with Rewrite and Transform, split by what they change. Every
  stored step

      %{"plugin" => "request_transform", "settings" => %{"transformations" => list}}

  becomes, in its place, a `rewrite` step with direction `request` holding
  the entries of `list` whose type is not `body` under `rewrites`,
  followed by a `transform` step with direction `request` holding the
  `body` ones under `actions`, without their `"type": "body"` (a Transform
  step holds body actions only, so they carry no type), each in their
  order. A side with no entries gives no step, except that a step with no
  transformations at all becomes one empty `rewrite` step, so no step
  disappears. A `response_transform` step is split the same way with
  direction `response`. Other steps are kept as they are, in order.

  Compiled versions embed the prepared steps, plugin modules included, so
  they are deleted with their status rows (each tenant runs interpreted
  until it compiles again), and proxy-user pins to a compiled version are
  cleared; a pin forcing interpreted evaluation (0) is kept.

  `down` maps each `rewrite` / `transform` step back to a
  `request_transform` / `response_transform` step of its direction holding
  its list as `transformations`: a Rewrite step's rewrites as they are, a
  Transform step's actions with `"type": "body"` added back; split steps are not merged again, and
  compiled versions do not come back.

  Written by hand: no resource attribute changed, so `mix ash.codegen` has
  nothing to generate.
  """

  use Ecto.Migration

  def up do
    execute """
    UPDATE pipelines p SET steps = COALESCE((
      SELECT jsonb_agg(x.new_step ORDER BY e.ord, x.sub)
      FROM jsonb_array_elements(p.steps) WITH ORDINALITY AS e(step, ord)
      CROSS JOIN LATERAL (
        SELECT CASE e.step ->> 'plugin'
                 WHEN 'request_transform' THEN 'request'
                 WHEN 'response_transform' THEN 'response'
               END AS direction,
               #{entries("IS DISTINCT FROM", "t.entry")} AS head,
               #{entries("=", "t.entry - 'type'")} AS body
      ) parts
      CROSS JOIN LATERAL (
        SELECT 1 AS sub, #{step("rewrite", "rewrites", "parts.head")} AS new_step
         WHERE parts.direction IS NOT NULL
           AND (jsonb_array_length(parts.head) > 0 OR jsonb_array_length(parts.body) = 0)
        UNION ALL
        SELECT 2, #{step("transform", "actions", "parts.body")}
         WHERE parts.direction IS NOT NULL
           AND jsonb_array_length(parts.body) > 0
        UNION ALL
        SELECT 1, e.step
         WHERE parts.direction IS NULL
      ) x
    ), '[]'::jsonb)
    WHERE jsonb_typeof(p.steps) = 'array'
      AND (p.steps @> '[{"plugin": "request_transform"}]'
           OR p.steps @> '[{"plugin": "response_transform"}]')
    """

    clear_compiled()
  end

  def down do
    execute """
    UPDATE pipelines p SET steps = (
      SELECT jsonb_agg(
        CASE
          WHEN e.step ->> 'plugin' = 'rewrite' THEN #{old_step(list("rewrites"))}
          WHEN e.step ->> 'plugin' = 'transform' THEN #{old_step(typed_actions())}
          ELSE e.step
        END ORDER BY e.ord)
      FROM jsonb_array_elements(p.steps) WITH ORDINALITY AS e(step, ord)
    )
    WHERE jsonb_typeof(p.steps) = 'array'
      AND (p.steps @> '[{"plugin": "rewrite"}]' OR p.steps @> '[{"plugin": "transform"}]')
    """

    clear_compiled()
  end

  defp clear_compiled do
    execute "DELETE FROM compiled_pipeline_modules"
    execute "DELETE FROM pipeline_compilation_status"

    execute "UPDATE proxy_users SET compiled_pipelines_version = NULL WHERE compiled_pipelines_version > 0"
  end

  # The step's list under `key`, `[]` when absent or not a list.
  defp list(key \\ "transformations") do
    "(CASE WHEN jsonb_typeof(e.step -> 'settings' -> '#{key}') = 'array' " <>
      "THEN e.step -> 'settings' -> '#{key}' ELSE '[]'::jsonb END)"
  end

  # The entries of the step's list whose type compares to 'body' with
  # `operator`, each written as `entry`, in list order; `[]` for none.
  defp entries(operator, entry) do
    "COALESCE((SELECT jsonb_agg(#{entry} ORDER BY t.ord) " <>
      "FROM jsonb_array_elements(#{list()}) WITH ORDINALITY AS t(entry, ord) " <>
      "WHERE t.entry ->> 'type' #{operator} 'body'), '[]'::jsonb)"
  end

  defp step(plugin, key, entries) do
    "jsonb_build_object('plugin', '#{plugin}', 'settings', " <>
      "jsonb_build_object('direction', parts.direction, '#{key}', #{entries}))"
  end

  # A Transform step's actions with `"type": "body"` put back in front
  # (an entry that is not an object is kept as it is).
  defp typed_actions do
    "COALESCE((SELECT jsonb_agg(CASE WHEN jsonb_typeof(a.entry) = 'object' " <>
      "THEN '{\"type\": \"body\"}'::jsonb || a.entry ELSE a.entry END ORDER BY a.ord) " <>
      "FROM jsonb_array_elements(#{list("actions")}) WITH ORDINALITY AS a(entry, ord)), '[]'::jsonb)"
  end

  defp old_step(transformations) do
    "jsonb_build_object('plugin', " <>
      "CASE WHEN e.step -> 'settings' ->> 'direction' = 'response' " <>
      "THEN 'response_transform' ELSE 'request_transform' END, " <>
      "'settings', jsonb_build_object('transformations', #{transformations}))"
  end
end
