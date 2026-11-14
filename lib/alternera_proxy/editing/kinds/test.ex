defmodule AlterneraProxy.Editing.Kinds.Test do
  @moduledoc """
  Tests in an editing session (`Editing.Kind`): `Testing.TestDocument`,
  `Editing.TestDraftDiff`, and `{:test_changed, _, id, _}` /
  `{:tests_deleted, _, ids, _}` on `"tests:<tenant_id>"`
  (`Testing.Changes.BroadcastTestChange`), of which only the session's own
  test is news.

  The live save check runs only checks without side effects: building a
  `Test` changeset spills a large response body to a file, so the
  resource's own validations run at Save. Here: the host pattern
  (`HostPattern.validate/1`) and each response header row's name, the rule
  the tests editor has always refused a save on (not blank only to be
  dropped, a valid token, no reserved header on a mock).

  A save writes only the fields the draft changes against the stored test
  it started from (`TestDocument.changed_fields/2`), so a field the system
  wrote meanwhile is left as it is.
  """

  @behaviour AlterneraProxy.Editing.Kind

  alias AlterneraProxy.Editing.TestDraftDiff
  alias AlterneraProxy.HostPattern
  alias AlterneraProxy.Testing.TestDocument
  alias AlterneraProxy.Testing.TestFromExchange
  alias Ash.Error.Changes.InvalidAttribute
  alias Ash.Error.Invalid

  @token ~r/^[a-zA-Z0-9!#$%&'*+\-.^_`|~]+$/

  @impl true
  def resource, do: AlterneraProxy.Testing.Test

  @impl true
  def version_resource, do: AlterneraProxy.Testing.Test.Version

  @impl true
  def document, do: TestDocument

  @impl true
  def draft_diff(base, draft, log), do: TestDraftDiff.diff(base, draft, log)

  @impl true
  def validate(document, _stored, _tenant_id) do
    host_errors(document["host_pattern"])
    |> Map.merge(header_errors(document))
  end

  @impl true
  def update_attrs(document, base), do: TestDocument.changed_fields(document, base)

  @impl true
  def refuse_save(document, _stored, _tenant_id) do
    case header_errors(document) do
      errors when errors == %{} ->
        :ok

      errors ->
        message =
          "Cannot save test with invalid headers: " <>
            Enum.map_join(errors, ", ", fn {_id, [message | _]} -> message end)

        {:error,
         Invalid.exception(
           errors: [
             InvalidAttribute.exception(
               field: :response_headers,
               message: message
             )
           ]
         )}
    end
  end

  @impl true
  def stale?(%AlterneraProxy.Testing.Errors.StaleTest{}), do: true
  def stale?(%{errors: errors}) when is_list(errors), do: Enum.any?(errors, &stale?/1)
  def stale?(_error), do: false

  @impl true
  def topic(tenant_id), do: "tests:#{tenant_id}"

  @impl true
  def outside({:test_changed, tenant_id, id, _meta}, tenant_id, id) when is_binary(id),
    do: :changed

  def outside({:tests_deleted, tenant_id, ids, _meta}, tenant_id, id) when is_binary(id),
    do: if(id in ids, do: :deleted, else: :other)

  def outside(_message, _tenant_id, _id), do: :other

  @impl true
  def noun, do: "test"

  defp host_errors(pattern) when is_binary(pattern) and pattern != "" do
    case HostPattern.validate_match_host(pattern) do
      {:error, reason} ->
        %{"host_pattern" => [HostPattern.match_host_message(pattern, reason)]}

      _ok ->
        %{}
    end
  end

  defp host_errors(_pattern), do: %{}

  # A row being typed may be nameless (it is not stored); a named one must
  # be a header token, and a mock may not set a header the proxy owns.
  defp header_errors(document) do
    mock? = document["type"] == "mock"

    for %{"id" => id, "name" => name} = row <- document["response_headers"] || [],
        row["enabled"] != false,
        message = header_refusal(String.trim(name || ""), mock?),
        into: %{} do
      {id, [message]}
    end
  end

  defp header_refusal("", _mock?), do: nil

  defp header_refusal(name, mock?) do
    cond do
      not Regex.match?(@token, name) -> "#{name} is not a valid header name"
      mock? and TestFromExchange.reserved_header?(name) -> "#{name} is set by the proxy"
      true -> nil
    end
  end
end
