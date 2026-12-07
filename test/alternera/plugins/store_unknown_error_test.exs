defmodule Alternera.Plugins.StoreUnknownErrorTest do
  @moduledoc """
  A store error the Store step does not know (the SDK types one as any
  atom) fails the step `store_unavailable`, a type it declares, with the
  reason in its message, rather than crashing it.

  async: false — swaps the global `:alternera_plugin_sdk, :host` app-env
  key for a host whose store answers a reason nobody has seen.
  """
  use Alternera.DataCase, async: false

  import ExUnit.CaptureLog

  alias Alternera.Pipelines.Runner

  @real Application.compile_env!(:alternera_plugin_sdk, :host)

  defmodule OddHost do
    @moduledoc false
    @real Application.compile_env!(:alternera_plugin_sdk, :host)

    for {name, arity} <- @real.__info__(:functions), name != :store_get do
      args = Macro.generate_arguments(arity, __MODULE__)
      def unquote(name)(unquote_splicing(args)), do: @real.unquote(name)(unquote_splicing(args))
    end

    def store_get(_tenant, _name, _key), do: {:error, :store_brand_new_reason}
  end

  setup do
    Application.put_env(:alternera_plugin_sdk, :host, OddHost)
    on_exit(fn -> Application.put_env(:alternera_plugin_sdk, :host, @real) end)
  end

  test "an unknown reason fails the step store_unavailable, naming the reason" do
    tenant = Ecto.UUID.generate()

    step = %{
      "id" => "get",
      "plugin" => "store",
      "settings" => %{"operation" => "get", "store" => "s", "key" => "k"}
    }

    pipeline =
      Map.merge(
        %{id: "p", name: "p", tenant_id: tenant},
        Runner.prepare(%{on_receive: [step]}, %{tenant_id: tenant, pipeline_id: "p"})
      )

    request = %{method: "GET", host: "h", url: "http://h/", path: "/", headers: %{}}
    {result, _log} = with_log(fn -> Runner.run_request(pipeline, request) end)

    assert result.status == :error
    assert result.error.type == "store_unavailable"
    assert result.error.message =~ ":store_brand_new_reason"
  end
end
