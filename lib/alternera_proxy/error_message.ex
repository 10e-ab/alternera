defmodule AlterneraProxy.ErrorMessage do
  @moduledoc """
  Turns an Ash error into one sentence for a human, in the two styles this
  application needs, with the same suppression rules behind both.

    * `human/1` — for a flash message or toast. Field-scoped errors are
      prefixed with the field name so a multi-field form can tell WHICH input
      was rejected.
    * `detailed/1` — for API and MCP clients: the same sentence, with each
      error's code (`tenant_has_dependents: ...`) so a caller can branch on
      something stable.

  What both refuse to render is the point of having one module. An
  `Ash.Error.Forbidden` carries a policy breakdown — the whole
  `Policy Breakdown` report, wherever `show_policy_breakdowns?` is on, which
  is dev and test — and an `Ash.Error.Unknown` carries Splode bread crumbs, a
  raw `Postgrex.Error` dump and a filtered stacktrace. Neither belongs in a
  toast or on the wire; a denial says only that it was denied, and anything
  unexpected gets a generic sentence. Every call site logs the full error
  itself, which is where the detail belongs.

  Only `Ash.Error.Invalid` is rendered from its inner errors: those messages
  are written for the operator (`TenantHasDependents` naming what still
  blocks a tenant delete, a validation naming the field it rejected).
  """

  @denied "You don't have permission to perform this action"
  @unexpected "An unexpected error occurred — see the server logs for details"

  @doc "One sentence for a flash message; inner errors carry their field name."
  @spec human(term()) :: String.t()
  def human(error), do: render(error, :human)

  @doc "One sentence for an API/MCP client; inner errors carry their code."
  @spec detailed(term()) :: String.t()
  def detailed(error), do: render(error, :detailed)

  @doc """
  ONE inner error's message, with its `vars` substituted into the `%{…}`
  placeholders — "must have length of at least %{min}" becomes "must have
  length of at least 12".

  For a form that puts each message next to the input it belongs to, where
  both of `human/1`'s conventions are wrong: it prefixes the field name (the
  label already says it) and joins every error into one sentence (each input
  wants its own). The caller groups the errors by field; this renders one.

  A var whose value does not implement `String.Chars` leaves its placeholder
  standing rather than discarding the substitutions around it, and anything
  without a binary `:message` renders as "is invalid".
  """
  @spec field_message(term()) :: String.t()
  def field_message(%{message: message} = error) when is_binary(message) do
    error
    |> Map.get(:vars, [])
    |> Enum.reduce(message, fn {key, value}, acc ->
      case printable(value) do
        {:ok, string} -> String.replace(acc, "%{#{key}}", string)
        :error -> acc
      end
    end)
  end

  def field_message(_error), do: "is invalid"

  defp printable(value) do
    {:ok, to_string(value)}
  rescue
    Protocol.UndefinedError -> :error
  end

  # A denial says only that. Rendering `error.errors` here is what leaks the
  # policy breakdown, so this clause deliberately comes before the class one.
  defp render(%Ash.Error.Forbidden{}, _style), do: @denied

  defp render(%Ash.Error.Unknown{}, _style), do: @unexpected

  defp render(%{errors: [_ | _] = errors}, style) do
    Enum.map_join(errors, separator(style), &render(&1, style))
  end

  defp render(error, style) when is_exception(error) do
    label(error, style) <> clean_message(error)
  end

  defp render(error, _style) when is_binary(error), do: error
  defp render(error, _style), do: inspect(error)

  defp separator(:human), do: ", "
  defp separator(:detailed), do: "; "

  defp label(%{field: field}, :human) when not is_nil(field), do: "#{field}: "

  defp label(%module{}, :detailed) do
    code = module |> Module.split() |> List.last() |> Macro.underscore()
    "#{code}: "
  end

  defp label(_error, _style), do: ""

  # An invalid attribute whose value is nil says "Value: nil" after its
  # message. Ash puts that nil there itself when it builds the error from a
  # field and a message (`Ash.Changeset.add_error/2` with a keyword list), so
  # it is not the value that was refused, and it is left out.
  defp clean_message(%Ash.Error.Changes.InvalidAttribute{value: nil} = error),
    do: Exception.message(%{error | has_value?: false, bread_crumbs: []})

  # Splode (Ash) errors prepend a "Bread Crumbs:" block naming the action path
  # to their message — useful in logs, noise in a message for a person.
  defp clean_message(%{bread_crumbs: _} = error),
    do: Exception.message(%{error | bread_crumbs: []})

  defp clean_message(error), do: Exception.message(error)
end
