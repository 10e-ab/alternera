defmodule AlterneraProxy.Plugin.UnresolvedVariableError do
  @moduledoc """
  Raised when a step's `{{NAME}}` or `{{secret.NAME}}` reference has no
  value (`Pipelines.TenantVars.resolve!/3`). The runner turns it into the
  step's failure with error type `unresolved_variable`
  (`Pipelines.Runner`, around every `call/3`), so a plugin that resolves deep
  inside its own code (a header rewrite, a template) needs no error path
  of its own. The message names the reference, never a value.
  """

  defexception [:message]

  @type t :: %__MODULE__{message: String.t()}

  @doc "The error type the step fails with."
  @spec type() :: String.t()
  def type, do: "unresolved_variable"
end
