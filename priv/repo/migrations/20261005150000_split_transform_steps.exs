defmodule AlterneraProxy.Repo.Migrations.SplitTransformSteps do
  @moduledoc """
  Replaces the Transform plugin with two: every stored step
  `%{"plugin" => "transform", "settings" => %{"request" => r, "response" => s}}`
  becomes a `request_transform` step holding `r` followed by a
  `response_transform` step holding `s`, in the step's place. A side with
  no transformations gives no step, except that a Transform step with none
  at all becomes one empty `request_transform`, so no step disappears.
  Other steps are kept as they are, in order.

  Compiled versions embed the prepared steps, plugin modules included, so
  they are deleted with their status rows (each tenant runs interpreted
  until it compiles again), and proxy-user pins to a compiled version are
  cleared; a pin forcing interpreted evaluation (0) is kept.

  `down` maps each `request_transform` / `response_transform` step back to
  a Transform step holding that one side; compiled versions do not come
  back.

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
        SELECT 1 AS sub,
               jsonb_build_object('plugin', 'request_transform',
                 'settings', jsonb_build_object('transformations', #{side("request")})) AS new_step
         WHERE e.step ->> 'plugin' = 'transform'
           AND (jsonb_array_length(#{side("request")}) > 0
                OR jsonb_array_length(#{side("response")}) = 0)
        UNION ALL
        SELECT 2,
               jsonb_build_object('plugin', 'response_transform',
                 'settings', jsonb_build_object('transformations', #{side("response")}))
         WHERE e.step ->> 'plugin' = 'transform'
           AND jsonb_array_length(#{side("response")}) > 0
        UNION ALL
        SELECT 1, e.step
         WHERE e.step ->> 'plugin' IS DISTINCT FROM 'transform'
      ) x
    ), '[]'::jsonb)
    WHERE jsonb_typeof(p.steps) = 'array' AND p.steps @> '[{"plugin": "transform"}]'
    """

    clear_compiled()
  end

  def down do
    execute """
    UPDATE pipelines p SET steps = (
      SELECT jsonb_agg(
        CASE e.step ->> 'plugin'
          WHEN 'request_transform' THEN jsonb_build_object('plugin', 'transform',
            'settings', jsonb_build_object('request', COALESCE(e.step -> 'settings' -> 'transformations', '[]'::jsonb)))
          WHEN 'response_transform' THEN jsonb_build_object('plugin', 'transform',
            'settings', jsonb_build_object('response', COALESCE(e.step -> 'settings' -> 'transformations', '[]'::jsonb)))
          ELSE e.step
        END ORDER BY e.ord)
      FROM jsonb_array_elements(p.steps) WITH ORDINALITY AS e(step, ord)
    )
    WHERE jsonb_typeof(p.steps) = 'array'
      AND (p.steps @> '[{"plugin": "request_transform"}]'
           OR p.steps @> '[{"plugin": "response_transform"}]')
    """

    clear_compiled()
  end

  defp clear_compiled do
    execute "DELETE FROM compiled_pipeline_modules"
    execute "DELETE FROM pipeline_compilation_status"

    execute "UPDATE proxy_users SET compiled_pipelines_version = NULL WHERE compiled_pipelines_version > 0"
  end

  # One side's list of a Transform step, `[]` when absent or not a list.
  defp side(key) do
    "(CASE WHEN jsonb_typeof(e.step -> 'settings' -> '#{key}') = 'array' " <>
      "THEN e.step -> 'settings' -> '#{key}' ELSE '[]'::jsonb END)"
  end
end
