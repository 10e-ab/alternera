defmodule AlterneraProxy.Repo.Migrations.PipelineSections do
  @moduledoc """
  A pipeline's flat `steps` list becomes three sections (043 phase 1):
  `on_receive`, `on_send` and `on_error`, each a list of nodes, plus
  `deadline_ms`, the pipeline's budget of step time (`Pipelines.Runner`).

  The columns are the ones `mix ash.codegen pipeline_sections` writes for
  the resource (`Pipelines.Pipeline`), except that the three sections are
  added as plain `jsonb` arrays by hand, as `steps` was: a migration's
  `{:array, :map}` would make them `jsonb[]`, which the data step cannot
  write. The data step between the add
  and the drop is by hand, the same rule `Pipelines.Sections.split_flat/2`
  applies to an older export:

    * `on_receive` gets every step whose `settings.direction` is not
      `"response"` (Configuration and a step with no direction included),
      `on_send` the rest, each in stored order;
    * each moved step loses `settings.direction` (the section is its
      phase) and gets `"on_error": "continue"`, so a release does not
      change how an existing pipeline handles a failing step (a new step
      fails the exchange by default);
    * `on_error` is empty and `deadline_ms` takes the default.

  The pipelines' versions (`pipelines_versions.changes`) are moved the
  same way, so a restored version has sections too.

  Compiled versions embed the prepared steps, so they are deleted with
  their status rows (each tenant runs interpreted until it compiles
  again), and proxy-user pins to a compiled version are cleared; a pin
  forcing interpreted evaluation (0) is kept.

  `down` puts the steps back into `steps`, `on_receive` first, a Rewrite,
  Transform, Script or Map step with the `direction` of its section and
  every On send step with `response`, so a later `up` files each one back
  under its section. A flat list cannot hold a container: a
  `choice` or a `try` is dropped with everything in it, and so is
  `on_error`; `on_error` and `timeout_ms` keys come off every step.
  """

  use Ecto.Migration

  @default_deadline_ms 10_000

  def up do
    # Plain `jsonb` arrays, as `steps` was (`{:array, :map}` in a migration
    # would make `jsonb[]`, which the data step below cannot write).
    for section <- ~w(on_receive on_send on_error) do
      execute "ALTER TABLE pipelines ADD COLUMN #{section} jsonb NOT NULL DEFAULT '[]'::jsonb"
    end

    alter table(:pipelines) do
      add :deadline_ms, :bigint, null: false, default: @default_deadline_ms
    end

    flush()

    Enum.each(statements(:up), &execute/1)
    clear_compiled()

    alter table(:pipelines) do
      remove :steps
    end
  end

  def down do
    execute "ALTER TABLE pipelines ADD COLUMN steps jsonb NOT NULL DEFAULT '[]'::jsonb"

    flush()

    Enum.each(statements(:down), &execute/1)
    clear_compiled()

    alter table(:pipelines) do
      remove :deadline_ms
      remove :on_error
      remove :on_send
      remove :on_receive
    end
  end

  @doc "The statements that move the steps, for `up` or `down` (a test runs them too)."
  def statements(:up),
    do: [
      """
      UPDATE pipelines p
         SET on_receive = #{section("p.steps", :request)},
             on_send = #{section("p.steps", :response)},
             on_error = '[]'::jsonb,
             deadline_ms = #{@default_deadline_ms}
       WHERE jsonb_typeof(p.steps) = 'array'
      """,
      """
      UPDATE pipelines_versions v
         SET changes = (v.changes - 'steps') || jsonb_build_object(
               'on_receive', #{section("v.changes -> 'steps'", :request)},
               'on_send', #{section("v.changes -> 'steps'", :response)},
               'on_error', '[]'::jsonb)
       WHERE jsonb_typeof(v.changes -> 'steps') = 'array'
      """
    ]

  def statements(:down),
    do: [
      """
      UPDATE pipelines p
         SET steps = #{flat("p.on_receive", "p.on_send")}
      """,
      """
      UPDATE pipelines_versions v
         SET changes = (v.changes - 'on_receive' - 'on_send' - 'on_error' - 'deadline_ms')
               || jsonb_build_object('steps', #{flat("v.changes -> 'on_receive'", "v.changes -> 'on_send'")})
       WHERE v.changes ? 'on_receive' OR v.changes ? 'on_send'
      """
    ]

  # The steps of a flat list that go to one section, moved: no direction,
  # the `continue` policy, stored order kept.
  defp section(steps, side) do
    where =
      case side do
        :request -> "COALESCE(e.step -> 'settings' ->> 'direction', '') <> 'response'"
        :response -> "e.step -> 'settings' ->> 'direction' = 'response'"
      end

    """
    COALESCE((SELECT jsonb_agg(
                jsonb_set(e.step #- '{settings,direction}', '{on_error}', '"continue"')
                ORDER BY e.ord)
              FROM jsonb_array_elements(#{steps}) WITH ORDINALITY AS e(step, ord)
             WHERE #{where}), '[]'::jsonb)
    """
  end

  # Both sections as one flat list, each plugin step with its section's
  # direction; containers are left out.
  defp flat(request, response) do
    """
    COALESCE((SELECT jsonb_agg(s.step ORDER BY s.side, s.ord) FROM (
       SELECT 0 AS side, e.ord,
              #{directed("e.step - 'on_error' - 'timeout_ms'", "request")} AS step
         FROM jsonb_array_elements(CASE WHEN jsonb_typeof(#{request}) = 'array' THEN #{request} ELSE '[]'::jsonb END)
              WITH ORDINALITY AS e(step, ord)
        WHERE NOT (e.step ? 'type')
       UNION ALL
       SELECT 1 AS side, e.ord,
              #{directed("e.step - 'on_error' - 'timeout_ms'", "response")} AS step
         FROM jsonb_array_elements(CASE WHEN jsonb_typeof(#{response}) = 'array' THEN #{response} ELSE '[]'::jsonb END)
              WITH ORDINALITY AS e(step, ord)
        WHERE NOT (e.step ? 'type')) AS s), '[]'::jsonb)
    """
  end

  # The plugins whose settings take a direction get one back. An On send
  # step of any other plugin (Respond, Fail, Call) is marked `response`
  # too: `up` files a step without one under On receive, so it would come
  # back on the wrong side. Code from before sections does not know those
  # plugins and keeps them as they are.
  defp directed(step, "response") do
    """
    (CASE WHEN jsonb_typeof((#{step}) -> 'settings') = 'object'
          THEN jsonb_set(#{step}, '{settings,direction}', '"response"')
          ELSE #{step} END)
    """
  end

  defp directed(step, direction) do
    """
    (CASE WHEN (#{step}) ->> 'plugin' IN ('rewrite', 'transform', 'script', 'map')
          THEN jsonb_set(#{step}, '{settings,direction}', '"#{direction}"')
          ELSE #{step} END)
    """
  end

  defp clear_compiled do
    execute "DELETE FROM compiled_pipeline_modules"
    execute "DELETE FROM pipeline_compilation_status"

    execute "UPDATE proxy_users SET compiled_pipelines_version = NULL WHERE compiled_pipelines_version > 0"
  end
end
