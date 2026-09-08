defmodule ReactiveProxy.LicenseFixtures do
  @moduledoc """
  Signs licence keys with a throwaway Ed25519 pair for tests. Nothing here
  can produce a key the production public key accepts.
  """

  @prefix "RPL1-"

  @doc "A fresh `{public, private}` Ed25519 pair."
  def keypair, do: :crypto.generate_key(:eddsa, :ed25519)

  @doc """
  A signed key. `overrides` replace payload fields; the value `:drop` removes
  a field and `nil` encodes as JSON `null`. `raw_payload: binary` signs those
  bytes verbatim instead.
  """
  def token(private_key, overrides \\ %{}) do
    payload =
      case overrides do
        %{raw_payload: raw} ->
          raw

        _ ->
          %{
            "v" => 1,
            "id" => "lic_test",
            "name" => "Acme AB",
            "issued" => "2026-01-01",
            "expires" => "2030-01-01"
          }
          |> Map.merge(Map.new(overrides, fn {k, v} -> {to_string(k), v} end))
          |> Enum.reject(fn {_k, v} -> v == :drop end)
          |> Map.new()
          |> Jason.encode!()
      end

    signature = :crypto.sign(:eddsa, :none, payload, [private_key, :ed25519])
    @prefix <> Base.url_encode64(payload <> signature, padding: false)
  end

  @doc """
  Makes `token` this node's licence under a public key that verifies it,
  without touching the database, and restores the no-key state on exit.
  Mutates global application env: callers must be `async: false`.
  """
  def load(token, public_key) do
    Application.put_env(:reactive_proxy, :licensing_public_key, public_key)
    ReactiveProxy.Licensing.activate(token)

    ExUnit.Callbacks.on_exit(fn ->
      Application.delete_env(:reactive_proxy, :licensing_public_key)
      ReactiveProxy.Licensing.activate(nil)
    end)

    :ok
  end
end
