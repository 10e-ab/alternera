defmodule AlterneraProxy.Plugins.Template do
  @moduledoc """
  Resolves a template a step's settings hold (a Respond body or header,
  a Fail message) against the exchange view (`Plugins.Location.view/0`),
  the way a Rewrite value is resolved (`HttpUtils.resolve_variables/2`):
  `${var.<name>}` from the view's variables (`${var.<name>.<path>}` a value inside one), `${error.<name>}` from the
  error a catch or On error handles, `${steps.<id>.<output>}` from the
  view's step outputs (`Pipelines.StepOutputs`, with an optional key or
  path after it), `${input.<name>}` from the inputs of the call the
  pipeline runs in (`Pipelines.CallInputs`), and the request's `${method}`,
  `${path}`, `${client_ip}`, `${request_id}` and `${timestamp}`, a value
  of the pipeline's path template, `${path.<name>}` (`Pipelines.PathParams`),
  and
  `${allowed_methods}` (`Pipelines.AllowedMethods`); and
  the tenant's variables, `{{NAME}}` and `{{secret.NAME}}`, from the view's
  `tenant_vars` (`Pipelines.TenantVars`), which the runner puts on the view
  of a step that references one.

  A secret reference is checked and left as written: the value goes in
  where the request leaves the proxy (`Pipelines.WireSecrets`). Options:
  `allow_secret?: false` refuses a secret reference (a template whose
  result goes to the client or into an error). A reference that does not
  resolve raises `Pipelines.UnresolvedVariableError`.
  """

  alias AlterneraProxy.Proxy.HttpUtils

  @doc "The template resolved against `view`; a template without `${` or `{{` comes back as it is."
  @spec resolve(String.t(), map(), keyword()) :: String.t()
  def resolve(template, view, opts \\ []) when is_binary(template) do
    data =
      (Map.get(view, :request) || %{})
      |> Map.put(:pipeline_vars, Map.get(view, :vars) || %{})
      |> Map.put(:pipeline_error, Map.get(view, :error))
      |> Map.put(:pipeline_steps, Map.get(view, :steps))
      |> Map.put(:pipeline_input, Map.get(view, :input))
      |> Map.put(:pipeline_context, Map.get(view, :context))
      |> Map.put(:tenant_vars, Map.get(view, :tenant_vars))
      |> Map.put(:allow_secret?, Keyword.get(opts, :allow_secret?, true))

    HttpUtils.resolve_variables(template, data)
  end
end
