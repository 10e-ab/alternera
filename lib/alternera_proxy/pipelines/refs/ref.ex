defmodule AlterneraProxy.Pipelines.Refs.Ref do
  @moduledoc """
  One place a pipeline names something by name (`Pipelines.Refs`).

    * `kind`: what is named: a step (`:step`), a key of a step's keyed
      output (`:step_output`, `scope` `{step_id, output}`, the output nil
      for a place that reads the step whole), a variable (`:var`), a
      context value (`:context`), an input parameter (`:input`; a Call or
      For each step's passed input is one, `:call_input`, in the calling
      pipeline), an inner parameter (`:inner`) or a store (`:store`).
    * `name`: the name; nil for a place that may name any of its kind (a
      script reaching `steps` by a computed name, or reading the whole
      `context`), which is then `{:uncertain, reason}`.
    * `section`, `node`: the section (`:before`, …) and the node's id, or its
      path (`Pipelines.Node`) when it has none; nil for a term that is no
      pipeline's lists.
    * `path`: the keys and list positions from the root of the term the
      finder read to the place: the map that holds the name for a
      `:location`, `:condition`, `:call_input` or `:declaration`, the text for
      a `:template`, the step's settings for a `:lua` read (the plugin knows
      where its text is).
    * `form`: how it is named (above); `role`: `:read`, `:write` or `:declare`.
    * `certainty`: `:certain`, or `{:uncertain, reason}` when the finder cannot
      say that this is the name or all of it.
  """

  @type kind :: :step | :step_output | :var | :context | :input | :inner | :store
  @type form :: :location | :condition | :template | :lua | :declaration | :call_input
  @type role :: :read | :write | :declare
  @type certainty :: :certain | {:uncertain, String.t()}

  @type t :: %__MODULE__{
          kind: kind(),
          name: String.t() | nil,
          scope: {String.t(), String.t() | nil} | nil,
          pipeline_id: String.t() | nil,
          section: atom() | nil,
          node: String.t() | nil,
          path: [term()],
          form: form(),
          role: role(),
          certainty: certainty()
        }

  defstruct [
    :kind,
    :name,
    :scope,
    :pipeline_id,
    :section,
    :node,
    :path,
    :form,
    :role,
    certainty: :certain
  ]
end
