defmodule Alternera.Pipelines.Triggers.Unit do
  @moduledoc """
  A trigger in one environment: what runs, keeps a state and holds a
  lease (docs/ENVIRONMENTS_DESIGN.md, step 4e).

  A trigger runs in Live (`runs_in_live`, the default environment, `nil`
  here) and in each of its `environment_ids`, each place a unit
  `{trigger_id, environment_id | nil}` of its own: a runner
  (`Triggers.Runner`) per unit, a lease and a state row
  (`Pipelines.TriggerState`, keyed by both, Live's environment the nil
  UUID). A run in an environment runs the pipeline as that environment
  serves it, with its variables, stores, settings and gates
  (`Triggers.Run`), and a source's settings resolve its variables
  (`Triggers.Source`).

  The trigger a runner holds carries its environment in its metadata
  (`put/2`, `environment/1`), so the code that takes a trigger needs no
  second argument.
  """

  alias Alternera.Licensing
  alias Alternera.Pipelines.Trigger
  alias Alternera.Repo

  @typedoc "A trigger in one environment, nil for Live."
  @type t :: {String.t(), String.t() | nil}

  # Live's environment in a state row's key: a key column cannot be null.
  @live "00000000-0000-0000-0000-000000000000"

  @doc "The nil UUID that stands for Live in a state row's key."
  @spec live_uuid() :: String.t()
  def live_uuid, do: @live

  @doc """
  The environments `trigger` runs in, Live as nil first. Without the
  `environments` licence, Live only, and only if it runs there.
  """
  @spec environments(Trigger.t()) :: [String.t() | nil]
  def environments(%Trigger{} = trigger) do
    live = if trigger.runs_in_live == false, do: [], else: [nil]

    if Licensing.feature_enabled?(:environments) do
      named = (trigger.environment_ids || []) |> Enum.map(&to_string/1) |> Enum.uniq()
      live ++ named
    else
      live
    end
  end

  @doc "`trigger` as it runs in `environment_id` (nil for Live)."
  @spec put(Trigger.t(), String.t() | nil) :: Trigger.t()
  def put(%Trigger{} = trigger, environment_id),
    do: Ash.Resource.put_metadata(trigger, :environment_id, environment_id)

  @doc "The environment the trigger runs in (`put/2`), nil for Live."
  @spec environment(Trigger.t()) :: String.t() | nil
  def environment(%Trigger{} = trigger),
    do: Ash.Resource.get_metadata(trigger, :environment_id)

  @doc "The unit of a trigger put in its environment (`put/2`)."
  @spec of(Trigger.t()) :: t()
  def of(%Trigger{id: id} = trigger), do: {id, environment(trigger)}

  @doc "A unit's key columns, `[trigger_id, environment_id]`, dumped for SQL."
  @spec params(t()) :: [binary()]
  def params({trigger_id, environment_id}),
    do: [Ecto.UUID.dump!(trigger_id), Ecto.UUID.dump!(environment_id || @live)]

  @doc """
  Inside a transaction: whether `unit`'s environment still exists,
  holding its row (`FOR KEY SHARE`) to the transaction's end, so the
  environment's delete waits for the write and its cleanup
  (`Triggers.forget_environment/2`, after the delete commits) sees it.
  A runner still going in a deleted environment writes no state row there
  again. Live always does.
  """
  @spec place_held?(t()) :: boolean()
  def place_held?({_trigger_id, nil}), do: true

  def place_held?({_trigger_id, environment_id}) do
    %{rows: rows} =
      Repo.query!("SELECT 1 FROM environments WHERE id = $1 FOR KEY SHARE", [
        Ecto.UUID.dump!(environment_id)
      ])

    rows != []
  end

  @doc """
  The reference of the notice a unit's runner raises while it fails:
  Live's is the one triggers always had, a named environment's adds its
  id.
  """
  @spec notice_reference(t()) :: String.t()
  def notice_reference({trigger_id, nil}), do: "pipeline_trigger_failing:" <> trigger_id

  def notice_reference({trigger_id, environment_id}),
    do: "pipeline_trigger_failing:" <> trigger_id <> ":" <> environment_id

  @doc "A unit in words, for a log line."
  @spec label(t()) :: String.t()
  def label({trigger_id, nil}), do: trigger_id
  def label({trigger_id, environment_id}), do: "#{trigger_id} (environment #{environment_id})"
end
