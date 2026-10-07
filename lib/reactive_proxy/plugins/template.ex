defmodule ReactiveProxy.Plugins.Template do
  @moduledoc """
  Resolves a template a step's settings hold (a Respond body or header,
  a Fail message) against the exchange view (`Plugins.Location.view/0`),
  the way a Rewrite value is resolved (`HttpUtils.resolve_variables/2`):
  `${var.<name>}` from the view's variables, `${error.<name>}` from the
  error a catch or On error handles, and the request's `${method}`,
  `${path}`, `${client_ip}`, `${request_id}` and `${timestamp}`.
  """

  alias ReactiveProxy.Proxy.HttpUtils

  @doc "The template resolved against `view`; a template without `${` comes back as it is."
  @spec resolve(String.t(), map()) :: String.t()
  def resolve(template, view) when is_binary(template) do
    data =
      (Map.get(view, :request) || %{})
      |> Map.put(:pipeline_vars, Map.get(view, :vars) || %{})
      |> Map.put(:pipeline_error, Map.get(view, :error))

    HttpUtils.resolve_variables(template, data)
  end
end
