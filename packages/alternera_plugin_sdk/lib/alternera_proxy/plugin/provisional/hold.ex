defmodule AlterneraProxy.Plugin.Provisional.Hold do
  @moduledoc """
  Provisional: added for the Throttle and Circuit breaker steps, and a change
  to it needs a changelog line but no new major (`docs/USER_PLUGINS_DESIGN.md`).

  A step in Before that holds something for the rest of the exchange: a turn
  of a throttle, a pass of a circuit breaker, anything the plugin wants back
  when the exchange ends. The step's request phase returns `{:hold, held}`
  or `{:hold, held, summary}` (`t:AlterneraProxy.Plugin.head_result/0`); the
  runner keeps `held`, opaque to it, under the step's pipeline and id, and
  gives it back to the plugin with `c:release/3` exactly once, on whichever
  path ends the exchange first:

    * the step's Close in After (`"plugin" => "close"`, `settings: %{of: step
      id}`, a node of the pipeline language the runner runs) runs: `{:response, status, headers}`, the response head as it reached
      After, whatever a step above the Close made of it;
    * the upstream failed before After ran: `{:error, type}`;
    * the exchange ended without After, or the request side unwound past
      the step's pipeline: `:not_sent`.

  `release/3` runs in the process that ends the exchange, which for the
  last path is the door's, so it must be short and must not block. A raise
  in it is logged with the step and the exchange goes on: nothing the
  client gets depends on the release. A summary it returns goes on the
  Close's outcome beside `released`, as what the release did.

  A plugin never needs a Close of its own: the Close is the generic "give
  back what step `of` holds", which the runner carries out itself, and the
  runner knows which plugin's hold that is. A save check pairs each holding step with one Close in
  After (`Pipelines.FlowCheck`).

  A step that holds nothing in a dry run or a pipeline test (its traffic is
  not the partner's) still returns a hold, so its Close closes it as on
  traffic, and `release/3` gets that empty term back.

  The three reads below are keys the host puts in the context of a request
  phase that `t:AlterneraProxy.Plugin.context/0` does not declare; a plugin
  reads them through this module, so that where the host keeps them can
  change without the plugin noticing.
  """

  alias AlterneraProxy.Plugin

  @typedoc """
  How the exchange ended for a hold: the response head as it reached After
  (headers as the exchange carries them, a map or a list of pairs), an
  upstream error by its type, or no response at all.
  """
  @type outcome ::
          {:response, non_neg_integer() | nil, map() | [{String.t(), String.t()}]}
          | {:error, String.t()}
          | :not_sent

  @doc """
  Gives back what the step held: `held` as the step returned it, `outcome`
  how the exchange ended, and `context` the step's own, as the request
  phase had it (tenant, pipeline, step id, path, owner), without the
  exchange. `{:ok, summary}` puts `summary` on the Close's outcome.
  """
  @callback release(held :: term(), outcome(), context :: map()) :: :ok | {:ok, map()}

  @doc """
  The process the exchange belongs to, which outlives the task a step may
  run in: what a hold on a process (a monitor, a lock) should name as its
  owner, so that a connection that closes gives the hold back on its exit.
  The calling process when the host set none.
  """
  @spec owner(Plugin.context()) :: pid()
  def owner(context), do: Map.get(context, :owner) || self()

  @doc """
  Whether the step runs in a pipeline test (`Pipelines.TestRun`), whose
  traffic is not the partner's: a step takes no real hold then, as in a dry
  run (`context.dry_run?`).
  """
  @spec test_run?(Plugin.context()) :: boolean()
  def test_run?(context), do: Map.get(context, :test_run?) == true

  @doc """
  In a preview (`context.dry_run?`) of an exchange this step refused, the
  refusal as the execution recorded it, with string keys (`"type"`,
  `"message"`, `"retry_after_ms"`), so the step refuses again and the
  preview shows what the exchange went through. Nil otherwise.
  """
  @spec recorded_refusal(Plugin.context()) :: map() | nil
  def recorded_refusal(context), do: Map.get(context, :recorded_refusal)
end
