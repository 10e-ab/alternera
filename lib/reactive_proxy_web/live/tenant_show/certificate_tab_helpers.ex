defmodule ReactiveProxyWeb.Live.TenantShow.CertificateTabHelpers do
  @moduledoc """
  Presentation helpers shared by the certificate tabs
  (`ServerCertificatesTab`, `ClientCertificatesTab`).

  These were byte-identical copies in both tabs. They are pure formatting
  and error-rendering — no assigns, no Ash calls — so a tab `import`s them
  rather than inheriting anything.

  `truncated_fingerprint/1` and `format_date/1` are public because the
  HEEx templates call them directly.
  """

  @doc """
  Renders an Ash error as a human-readable sentence for a flash message.

  Field-scoped errors are prefixed with the field name so the uploader can
  tell WHICH input was rejected — the certificate forms take several PEM
  fields at once.
  """
  @spec format_ash_error(term()) :: String.t()
  def format_ash_error(%Ash.Error.Forbidden{} = error) do
    case error.errors do
      [_ | _] = errors -> Enum.map_join(errors, ", ", &error_message/1)
      _ -> "You don't have permission to perform this action"
    end
  end

  def format_ash_error(%Ash.Error.Invalid{} = error) do
    Enum.map_join(error.errors, ", ", &error_message/1)
  end

  def format_ash_error(error) when is_binary(error), do: error
  def format_ash_error(error), do: inspect(error)

  @doc "One error's message, prefixed with its field when it has one."
  @spec error_message(term()) :: String.t()
  def error_message(err) when is_exception(err) do
    message = Exception.message(err)

    case err do
      %{field: field} when not is_nil(field) -> "#{field}: #{message}"
      _ -> message
    end
  end

  def error_message(%{message: message}) when is_binary(message), do: message
  def error_message(err), do: inspect(err)

  @doc "Normalizes an empty/whitespace-only form field to `nil` (optional PEM fields)."
  @spec blank_to_nil(String.t() | nil) :: String.t() | nil
  def blank_to_nil(nil), do: nil

  def blank_to_nil(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  @doc "Fingerprint shortened for table display; `\"—\"` when absent."
  @spec truncated_fingerprint(String.t() | nil) :: String.t()
  def truncated_fingerprint(nil), do: "—"

  def truncated_fingerprint(fingerprint) do
    if String.length(fingerprint) > 16 do
      String.slice(fingerprint, 0, 16) <> "…"
    else
      fingerprint
    end
  end

  @doc "Date-only rendering for validity columns."
  @spec format_date(DateTime.t() | nil) :: String.t()
  def format_date(nil), do: "—"
  def format_date(%DateTime{} = dt), do: Calendar.strftime(dt, "%Y-%m-%d")
end
