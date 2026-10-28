defmodule AlterneraProxy.Repo.Migrations.BindScriptBodyGlobals do
  @moduledoc """
  A Script step no longer gets the globals `body` and `content_type`: it
  reads `req.body` and `req.content_type` on a request step, `res.body`
  and `res.content_type` on a response step (`Plugins.Script.Lua`). Every
  stored script that names either gets one first line binding them from
  its side,

      local body, content_type = req.body, req.content_type

  (`res.` on a response step), so it runs as it did without its Lua being
  read or edited. A script that names neither, or already starts with that
  line, is left as it is. The pipelines' steps and the steps in their
  versions (`pipelines_versions.changes`) both, so a restored version runs
  too.

  Compiled versions embed the scripts, so they are deleted with their
  status rows (each tenant runs interpreted until it compiles again), and
  proxy-user pins to a compiled version are cleared; a pin forcing
  interpreted evaluation (0) is kept.

  `down` takes the line off again; compiled versions do not come back.

  Written by hand: no resource attribute changed, so `mix ash.codegen` has
  nothing to generate.
  """

  use Ecto.Migration

  # A name `body` or `content_type` not preceded by a dot (a field) nor
  # part of a longer name: what the old globals were read as.
  @bare ~S"(^|[^.[:alnum:]_])(body|content_type)([^[:alnum:]_]|$)"
  @line_pattern ~S"^local body, content_type = (req|res)\.body, (req|res)\.content_type\n"

  def up do
    Enum.each(statements(:up), &execute/1)
    clear_compiled()
  end

  def down do
    Enum.each(statements(:down), &execute/1)
    clear_compiled()
  end

  @doc "The statements that rewrite the steps, for `up` or `down` (a test runs them too)."
  def statements(:up),
    do: [
      update_pipelines(bound_steps("p.steps")),
      update_versions(bound_steps("v.changes -> 'steps'"))
    ]

  def statements(:down),
    do: [
      update_pipelines(unbound_steps("p.steps")),
      update_versions(unbound_steps("v.changes -> 'steps'"))
    ]

  defp update_pipelines(steps) do
    """
    UPDATE pipelines p SET steps = #{steps}
    WHERE jsonb_typeof(p.steps) = 'array' AND p.steps @> '[{"plugin": "script"}]'
    """
  end

  defp update_versions(steps) do
    """
    UPDATE pipelines_versions v SET changes = jsonb_set(v.changes, '{steps}', #{steps})
    WHERE jsonb_typeof(v.changes -> 'steps') = 'array'
      AND v.changes -> 'steps' @> '[{"plugin": "script"}]'
    """
  end

  # The steps with each script that names a bare global given the line.
  defp bound_steps(steps) do
    source = "(e.step -> 'settings' ->> 'source')"

    side =
      "(CASE e.step -> 'settings' ->> 'direction' WHEN 'request' THEN 'req' ELSE 'res' END)"

    """
    (SELECT jsonb_agg(
       CASE
         WHEN e.step ->> 'plugin' = 'script'
              AND #{source} ~ '#{@bare}'
              AND #{source} !~ '#{@line_pattern}'
         THEN jsonb_set(e.step, '{settings,source}', to_jsonb(
           'local body, content_type = ' || #{side} || '.body, ' || #{side} ||
           '.content_type' || E'\\n' || #{source}))
         ELSE e.step
       END ORDER BY e.ord)
     FROM jsonb_array_elements(#{steps}) WITH ORDINALITY AS e(step, ord))
    """
  end

  defp unbound_steps(steps) do
    source = "(e.step -> 'settings' ->> 'source')"

    """
    (SELECT jsonb_agg(
       CASE
         WHEN e.step ->> 'plugin' = 'script' AND #{source} ~ '#{@line_pattern}'
         THEN jsonb_set(e.step, '{settings,source}',
           to_jsonb(regexp_replace(#{source}, '#{@line_pattern}', '')))
         ELSE e.step
       END ORDER BY e.ord)
     FROM jsonb_array_elements(#{steps}) WITH ORDINALITY AS e(step, ord))
    """
  end

  defp clear_compiled do
    execute "DELETE FROM compiled_pipeline_modules"
    execute "DELETE FROM pipeline_compilation_status"

    execute "UPDATE proxy_users SET compiled_pipelines_version = NULL WHERE compiled_pipelines_version > 0"
  end
end
