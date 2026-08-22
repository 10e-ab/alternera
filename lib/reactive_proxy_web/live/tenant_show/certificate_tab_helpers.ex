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

  # Error rendering lives in NotificationHelpers now (it is used outside the
  # certificate tabs too); kept here so the tabs' imports keep working.
  defdelegate format_ash_error(error), to: ReactiveProxyWeb.NotificationHelpers
  defdelegate error_message(error), to: ReactiveProxyWeb.NotificationHelpers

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
