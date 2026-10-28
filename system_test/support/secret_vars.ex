defmodule AlterneraProxy.SystemTest.SecretVars do
  @moduledoc """
  Tenant variables for the spec-047 secrets and variables files: create
  them through the JSON:API, sweep them by key prefix, and the assertions
  every such file makes — a secret's value never in a recording, never a
  per-exchange token (`{{secret.NAME.<22 chars>}}`) anywhere a client or
  an operator can see it.

  Keys are upper case (`TenantVars` only resolves `[A-Z0-9_]+`), so every
  file passes its own prefix, e.g. `"ST047_INJ_"`.
  """

  import ExUnit.Assertions

  require Logger

  alias AlterneraProxy.SystemTest.PipelineScenarioHelper

  @doc """
  Creates the variable `name` (global, `secret?` or plain) and registers its
  removal on exit. Returns its id.
  """
  def create!(ctx, name, value, secret?) do
    attrs = %{key: name, value: value, is_secret: secret?, is_global: true, tenant_id: ctx.tenant.id}
    body = Jason.encode!(%{data: %{type: "variable", attributes: attrs}})

    case Req.post(url(ctx), body: body, headers: headers(ctx), retry: false) do
      {:ok, %{status: status, body: resp}} when status in [200, 201] ->
        id = get_in(resp, ["data", "id"])
        ExUnit.Callbacks.on_exit(fn -> delete(ctx, id) end)
        id

      other ->
        flunk("failed to create variable #{name}: #{inspect(other)}")
    end
  end

  @doc "Changes a variable's attributes (`value`, `is_secret`)."
  def update!(ctx, id, attrs) do
    body = Jason.encode!(%{data: %{type: "variable", id: id, attributes: attrs}})

    case Req.patch("#{url(ctx)}/#{id}", body: body, headers: headers(ctx), retry: false) do
      {:ok, %{status: 200}} -> :ok
      other -> flunk("failed to update variable #{id}: #{inspect(other)}")
    end
  end

  @doc "Deletes a variable; a missing one is fine."
  def delete(ctx, id) do
    case Req.delete("#{url(ctx)}/#{id}", headers: headers(ctx), retry: false) do
      {:ok, %{status: status}} when status in [200, 204, 404] ->
        :ok

      other ->
        Logger.error("SecretVars: could not delete variable #{id}: #{inspect(other)}")
        :error
    end
  end

  @doc "Deletes every variable whose key starts with `prefix` (leftovers of a killed run)."
  def sweep(ctx, prefix) do
    case Req.get(url(ctx), headers: headers(ctx), retry: false) do
      {:ok, %{status: 200, body: body}} ->
        for item <- body["data"] || [],
            String.starts_with?(get_in(item, ["attributes", "key"]) || "", prefix),
            do: delete(ctx, item["id"])

        :ok

      other ->
        Logger.error("SecretVars: could not list variables for cleanup: #{inspect(other)}")
        :error
    end
  end

  @doc "`{{secret.NAME}}`."
  def ref(name), do: "{{secret.#{name}}}"

  @doc "`{{NAME}}`."
  def plain_ref(name), do: "{{#{name}}}"

  @doc "A regex for `name`'s reference stamped with any per-exchange token."
  def stamped(name), do: ~r/\{\{secret\.#{Regex.escape(name)}\.[A-Za-z0-9_-]{22}\}\}/

  @doc """
  Asserts that `term` (a recorded exchange, an execution row, a response —
  anything) contains neither `value` nor a token-stamped reference to `name`.
  `what` names it in the failure.
  """
  def refute_leak(term, name, value, what) do
    shown = if is_binary(term), do: term, else: inspect(term, limit: :infinity, printable_limit: :infinity)
    refute String.contains?(shown, value), "#{what} holds the secret's value"
    refute shown =~ stamped(name), "#{what} holds a per-exchange token"
  end

  @doc "A header's value from a recorded header map (names stored original-case)."
  def header(headers, name) do
    name = String.downcase(name)

    Enum.find_value(headers || %{}, fn {key, value} ->
      if String.downcase(to_string(key)) == name, do: value
    end)
  end

  defp url(ctx), do: "#{PipelineScenarioHelper.api_base()}/tenants/#{ctx.tenant.id}/variables"

  defp headers(ctx),
    do: [{"authorization", "Bearer #{ctx.api_key}"}, {"content-type", "application/vnd.api+json"}]
end
