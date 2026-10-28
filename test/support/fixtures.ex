defmodule AlterneraProxy.Fixtures do
  @moduledoc """
  Helper functions for loading test fixtures.
  """

  @fixtures_dir Path.join([__DIR__, "fixtures"])

  @doc """
  Loads a fixture file and returns its contents.
  """
  def load_fixture(filename) do
    path = Path.join(@fixtures_dir, filename)
    File.read!(path)
  end

  @doc """
  Returns a valid test CA certificate PEM.
  """
  def test_ca_cert_pem do
    load_fixture("test_ca_cert.pem")
  end

  @doc """
  Returns an invalid PEM (not a certificate).
  """
  def invalid_pem do
    "This is not a valid PEM certificate"
  end

  @doc """
  Returns a PEM with corrupted base64 encoding.
  """
  def corrupted_pem do
    """
    -----BEGIN CERTIFICATE-----
    This is not valid base64!!!
    -----END CERTIFICATE-----
    """
  end

  @doc """
  Returns an empty string.
  """
  def empty_pem do
    ""
  end

  @doc """
  Creates a test tenant bypassing authorization policies.
  """
  def create_test_tenant(name \\ nil) do
    # Generate unique name if not provided
    tenant_name = name || "Test Tenant #{System.unique_integer([:positive])}"

    AlterneraProxy.Accounts.Tenant
    |> Ash.Changeset.for_create(:create, %{name: tenant_name})
    |> Ash.create!(authorize?: false)
  end
end
