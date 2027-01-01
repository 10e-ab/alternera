defmodule Alternera.ErrorMessage do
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

  A refused value is rendered (`Value: 7`) except where its field names a
  secret (`secret_field?/1`: a password, its confirmation, a token, a key).
  Ash keeps the value in an `InvalidAttribute` or `InvalidArgument` even
  for a `sensitive?` argument: a mismatched password confirmation carries
  the confirmation, a short password the password. For the same reason a
  log line about an action that takes a secret uses `loggable/2` with the
  action's input, never `inspect/1`, which prints every value and the
  changeset's errors again.
  """

  @denied "You don't have permission to perform this action"
  @unexpected "An unexpected error occurred — see the server logs for details"
  @read_only "the database is read-only"
  @no_answer "the database is not answering"

  @doc "One sentence for a flash message; inner errors carry their field name."
  @spec human(term()) :: String.t()
  def human(error), do: render(error, :human)

  @doc "One sentence for an API/MCP client; inner errors carry their code."
  @spec detailed(term()) :: String.t()
  def detailed(error), do: render(error, :detailed)

  @doc """
  The error for a log line about an action that takes a secret (a
  password): its class, then each inner error's code, field and message,
  and never a value it refused nor the changeset it carries. Unlike
  `human/1` and `detailed/1` it says what a denial was made of (an
  `AuthenticationFailed` among them), since the log is where that belongs.
  """
  @spec loggable(term()) :: String.t()
  def loggable(%{errors: [_ | _] = errors} = error) when is_exception(error) do
    class = error.__struct__ |> Module.split() |> List.last() |> Macro.underscore()
    class <> ": " <> Enum.map_join(errors, "; ", &loggable/1)
  end

  def loggable(error) when is_exception(error) do
    label(error, :detailed) <> field_part(error) <> String.trim(valueless_message(error))
  end

  def loggable(error) when is_binary(error), do: error
  def loggable(%module{}), do: "#{inspect(module)} (not shown)"
  def loggable(error) when is_atom(error), do: inspect(error)
  def loggable(_error), do: "(not shown)"

  @doc """
  `loggable/1` for an action whose input is at hand, with the value of every
  secret-named key of `input` (`secret_field?/1`; a form's params or an
  action's arguments) cut out of the line wherever it stands. `loggable/1`
  leaves the values out of the errors it knows, but an error it does not
  know (an `Ash.Error.Unknown`) prints its own free-form message, which can
  hold an inspected value; this removes the typed secret from that as well.
  """
  @spec loggable(term(), map()) :: String.t()
  def loggable(error, input) when is_map(input) do
    input
    |> Enum.filter(fn {key, value} -> secret_field?(key) and is_binary(value) and value != "" end)
    |> Enum.map(fn {_key, value} -> value end)
    # Longest first, so a secret that holds a shorter one is cut whole.
    |> Enum.sort_by(&byte_size/1, :desc)
    |> Enum.reduce(loggable(error), &String.replace(&2, &1, "[redacted]"))
  end

  defp field_part(%{field: field}) when not is_nil(field), do: "#{field}: "
  defp field_part(_error), do: ""

  @doc """
  Whether a field's value is a secret that no message prints: a name that
  holds `password`, `secret`, `token`, `api_key` or `private_key`.
  """
  @spec secret_field?(term()) :: boolean()
  def secret_field?(field) when is_atom(field) and not is_nil(field),
    do: secret_field?(Atom.to_string(field))

  def secret_field?(field) when is_binary(field),
    do: Regex.match?(~r/password|secret|token|api_key|private_key/i, field)

  def secret_field?(_field), do: false

  @doc """
  ONE inner error's message, with its `vars` substituted into the `%{…}`
  placeholders — "must have length of at least %{min}" becomes "must have
  length of at least 12".

  For a form that puts each message next to the input it belongs to, where
  both of `human/1`'s conventions are wrong: it prefixes the field name (the
  label already says it) and joins every error into one sentence (each input
  wants its own). The caller groups the errors by field; this renders one.

  A var whose value does not implement `String.Chars` leaves its placeholder
  standing rather than discarding the substitutions around it. A missing
  required value (`Ash.Error.Changes.Required`, which carries no `:message`)
  renders as "is required", anything else without a binary `:message` as
  "is invalid".
  """
  @spec field_message(term()) :: String.t()
  def field_message(%Ash.Error.Changes.Required{}), do: "is required"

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

  defp render(%Ash.Error.Unknown{} = error, _style), do: database(error) || @unexpected

  defp render(%{errors: [_ | _] = errors}, style) do
    Enum.map_join(errors, separator(style), &render(&1, style))
  end

  defp render(error, style) when is_exception(error) do
    label(error, style) <> clean_message(error)
  end

  defp render(error, _style) when is_binary(error), do: error
  defp render(error, _style), do: inspect(error)

  # The two errors an outage gives a save, which are not worth a look in the
  # logs. Ash has turned them into a string by now.
  defp database(%{errors: errors}) when is_list(errors) do
    Enum.find_value(errors, fn
      %{error: "** (Postgrex.Error) ERROR 25006 " <> _} -> @read_only
      %{error: "** (DBConnection.ConnectionError) " <> _} -> @no_answer
      _other -> nil
    end)
  end

  defp database(_error), do: nil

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

  # A secret's value is never shown (see the moduledoc).
  defp clean_message(%{field: field} = error)
       when is_struct(error, Ash.Error.Changes.InvalidAttribute) or
              is_struct(error, Ash.Error.Changes.InvalidArgument) do
    if secret_field?(field),
      do: valueless_message(error),
      else: Exception.message(%{error | bread_crumbs: []})
  end

  # Splode (Ash) errors prepend a "Bread Crumbs:" block naming the action path
  # to their message — useful in logs, noise in a message for a person.
  defp clean_message(%{bread_crumbs: _} = error),
    do: Exception.message(%{error | bread_crumbs: []})

  defp clean_message(error), do: Exception.message(error)

  # An `InvalidArgument` prints its value whatever it holds, so both kinds
  # are rendered as an `InvalidAttribute` that has none.
  defp valueless_message(error)
       when is_struct(error, Ash.Error.Changes.InvalidAttribute) or
              is_struct(error, Ash.Error.Changes.InvalidArgument) do
    fields = error |> Map.from_struct() |> Map.take([:field, :message, :vars])

    Ash.Error.Changes.InvalidAttribute
    |> struct(fields)
    |> Map.merge(%{has_value?: false, value: nil, bread_crumbs: []})
    |> Exception.message()
  end

  defp valueless_message(%{bread_crumbs: _} = error),
    do: Exception.message(%{error | bread_crumbs: []})

  defp valueless_message(error), do: Exception.message(error)
end
