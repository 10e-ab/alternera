defmodule AlterneraProxy.Test.StubEmailDeliverer do
  @moduledoc """
  Test double for `AlterneraProxy.Mailer.deliver/2`, substituted via
  `config :alternera_proxy, :email_deliverer` — see `AlterneraProxy.Email`'s
  moduledoc ("Test seams"). Lets a test observe the per-call SMTP config
  `AlterneraProxy.Email.deliver/1` builds (in particular, that an OAuth2
  access token landed in `:password`, or which `:auth` mode was used)
  without a real SMTP connection.

  Global `Application.put_env/3`, so installing it is only safe in
  `async: false` modules — same reasoning as
  `AlterneraProxy.Test.StubOAuthTokenRequester`. This seam only intercepts
  the NON-`:configured_mailer` branch of `Email.deliver/1`, so a test using
  it must also clear `config :alternera_proxy, :email_delivery` (set to
  `:configured_mailer` in `config/test.exs` for the rest of the suite) —
  `install/0` does this and restores it on exit.
  """

  @store __MODULE__.Store

  @doc """
  Points `Email` at this module, starts the handler store, and clears
  `config :alternera_proxy, :email_delivery` for the duration of the test (see
  moduledoc). All three are undone on test exit.
  """
  def install do
    # Supervised by the test, not linked to it: ExUnit stops the store
    # synchronously before the next test starts. A linked Agent dies
    # asynchronously with its test process, so the next install could see
    # `:already_started` for a store that is gone by the time it is used.
    spec = %{id: @store, start: {Agent, :start_link, [fn -> nil end, [name: @store]]}}

    case ExUnit.Callbacks.start_supervised(spec) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> Agent.update(@store, fn _ -> nil end)
    end

    Application.put_env(:alternera_proxy, :email_deliverer, __MODULE__)
    previous_delivery_mode = Application.get_env(:alternera_proxy, :email_delivery)
    Application.delete_env(:alternera_proxy, :email_delivery)

    ExUnit.Callbacks.on_exit(fn ->
      Application.delete_env(:alternera_proxy, :email_deliverer)

      case previous_delivery_mode do
        nil -> Application.delete_env(:alternera_proxy, :email_delivery)
        mode -> Application.put_env(:alternera_proxy, :email_delivery, mode)
      end
    end)

    :ok
  end

  @doc """
  Installs `fun` as the handler for the next call(s). `fun` receives
  `(email, config)` — `config` is the exact keyword list
  `AlterneraProxy.Mailer.deliver/2` would have received — and returns
  whatever `deliver/2` should return, e.g. `{:ok, :sent}` or
  `{:error, reason}`.
  """
  def stub(fun) when is_function(fun, 2) do
    Agent.update(@store, fn _ -> fun end)
  end

  def deliver(email, config) do
    case Agent.get(@store, & &1) do
      nil ->
        raise "#{inspect(__MODULE__)}: no handler installed — call stub/1 before the request"

      fun ->
        fun.(email, config)
    end
  end
end
