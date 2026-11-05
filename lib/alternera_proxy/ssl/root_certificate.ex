defmodule AlterneraProxy.SSL.RootCertificate do
  @moduledoc """
  Describes a root certificate as the trust store's screens show it: its
  SHA-256 fingerprint, a label (the subject CN, else its organization, else
  the subject), subject, organization, validity and PEM. Also normalises a
  fingerprint as an operator writes it.
  """

  require Logger

  alias AlterneraProxy.SSL.X509

  @type t :: %{
          fingerprint_sha256: String.t(),
          label: String.t(),
          subject: String.t(),
          organization: String.t() | nil,
          not_before: DateTime.t() | nil,
          not_after: DateTime.t() | nil,
          cert_pem: String.t(),
          der: binary()
        }

  @doc """
  Describes the first certificate in `pem`. `:error` when `pem` holds no
  certificate that decodes.
  """
  @spec describe_pem(String.t()) :: {:ok, t()} | :error
  def describe_pem(pem) when is_binary(pem) do
    case X509.certificate_ders(pem) do
      [der | _] -> describe_der(der)
      [] -> :error
    end
  end

  @doc "Describes one certificate DER. `:error` when it does not decode."
  @spec describe_der(binary()) :: {:ok, t()} | :error
  def describe_der(der) when is_binary(der) do
    case X509.decode_otp_certificate(der) do
      {:ok, otp} ->
        {not_before, not_after} =
          case X509.validity_window(otp) do
            {:ok, from, until} -> {from, until}
            :error -> {nil, nil}
          end

        subject = X509.subject_string(otp)

        {:ok,
         %{
           fingerprint_sha256: X509.fingerprint(der),
           label: X509.subject_common_name(otp) || X509.subject_organization(otp) || subject,
           subject: subject,
           organization: X509.subject_organization(otp),
           not_before: not_before,
           not_after: not_after,
           cert_pem: :public_key.pem_encode([{:Certificate, der, :not_encrypted}]),
           der: der
         }}

      :error ->
        Logger.warning("[RootCertificate] skipped a certificate that does not decode")
        :error
    end
  end

  @doc """
  Normalises a SHA-256 fingerprint as an operator writes it (any case,
  with or without `:` or spaces) to lowercase hex. `:error` unless it is 64
  hex digits.
  """
  @spec normalize_fingerprint(String.t()) :: {:ok, String.t()} | :error
  def normalize_fingerprint(text) when is_binary(text) do
    hex = text |> String.replace([":", " ", "-"], "") |> String.trim() |> String.downcase()
    if hex =~ ~r/\A[0-9a-f]{64}\z/, do: {:ok, hex}, else: :error
  end
end
