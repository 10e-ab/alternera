defmodule AlterneraProxy.LicenseFixtures do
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
    pause_loader()
    Application.put_env(:alternera_proxy, :licensing_public_key, public_key)
    AlterneraProxy.Licensing.activate(token)

    ExUnit.Callbacks.on_exit(fn ->
      Application.delete_env(:alternera_proxy, :licensing_public_key)
      AlterneraProxy.Licensing.activate(nil)
    end)

    :ok
  end

  @doc """
  Suspends `Licensing.Loader` until the test exits. Its periodic reload
  (`Loader.reload_interval_ms/0`, set to a day in `config/test.exs` so it
  does not fire mid-suite, but a minute anywhere a test env overrides it)
  re-reads the store, empty in a
  test, and activates that, dropping a key the test loaded with
  `Licensing.activate/1` between the load and the assertion. Call it
  before loading a key; the resume runs after the test's own `on_exit`
  restores the no-key state, and a tick that queued meanwhile reads the
  same empty store.
  """
  #
  # A loader caught mid-reload in a database checkout whose owner (a test
  # that just ended) has exited dies, and its supervisor starts a new one:
  # the suspend then exits with it, so it is tried again on the new one.
  def pause_loader(attempts \\ 5) do
    case Process.whereis(AlterneraProxy.Licensing.Loader) do
      nil ->
        :ok

      loader ->
        case suspend(loader) do
          :ok ->
            ExUnit.Callbacks.on_exit(fn ->
              if Process.alive?(loader), do: :sys.resume(loader)
            end)

          :exited when attempts > 1 ->
            Process.sleep(50)
            pause_loader(attempts - 1)

          :exited ->
            raise "Licensing.Loader could not be suspended"
        end
    end
  end

  defp suspend(loader) do
    :sys.suspend(loader)
  catch
    :exit, _reason -> :exited
  end
end
