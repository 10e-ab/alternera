defmodule Alternera.Plugin.TestHostTest do
  use ExUnit.Case, async: true

  alias Alternera.Plugin
  alias Alternera.Plugin.Inputs
  alias Alternera.Plugin.Location
  alias Alternera.Plugin.Provisional.Cache
  alias Alternera.Plugin.Test.Host
  alias Alternera.Plugin.UnresolvedVariableError
  alias Alternera.Plugins.PluginHost
  alias Alternera.Settings.Defaults

  defmodule Resolves do
    use Alternera.Plugin,
      sdk: 1,
      id: "test_host_resolves",
      name: "Resolves",
      description: "Resolves a tenant variable no tenant defines."

    alias Alternera.Plugin.Variables

    def init(settings), do: {:ok, settings}
    def describe(_settings), do: "resolves"
    def editor, do: __MODULE__

    def call(_inputs, _opts, context) do
      Variables.resolve("{{NOPE}}", %{tenant_vars: context.vars})
      {:ok, []}
    end
  end

  # A `reads_any` step that reads its own body and tells the test which
  # bodies its view held.
  defmodule SeesBodies do
    use Alternera.Plugin,
      sdk: 1,
      id: "test_host_sees_bodies",
      name: "Sees bodies",
      description: "Tells the test which bodies its view holds."

    def init(settings), do: {:ok, settings}
    def describe(_settings), do: "sees bodies"
    def editor, do: __MODULE__

    def signature(_settings, derived) do
      own = %{location: %{in: :response_body, path: nil}, at: []}
      %{derived | reads_any: true, reads: derived.reads ++ [own]}
    end

    def call(inputs, _opts, _context) do
      view = Inputs.view(inputs)
      send(self(), {:bodies, view.request_body, view.response_body})
      {:ok, []}
    end
  end

  test "Plugin.Test.run hands a step only the bodies it names and its phase's own, as the runner does" do
    view = %{Location.empty_view() | request_body: "req", response_body: "res"}
    context = Plugin.Test.context(%{phase: :response, side: :response, view: view})

    Plugin.Test.run(SeesBodies, :response, %{status: 200, headers: %{}}, %{}, context)
    assert_received {:bodies, nil, "res"}
  end

  test "the SDK falls back to the stand-in under mix test alone, and the proxy names its own host" do
    app = Path.join(:code.lib_dir(:alternera_plugin_sdk), "ebin/alternera_plugin_sdk.app")
    {:ok, [{:application, :alternera_plugin_sdk, spec}]} = :file.consult(app)

    # The SDK names no host of its own: with none configured it takes the
    # stand-in under `mix test` and refuses to guess anywhere else.
    refute Keyword.has_key?(spec[:env] || [], :host)
    assert Alternera.Plugin.Host.resolve(:error, true) == Host

    assert_raise RuntimeError, ~r/no plugin host is configured/, fn ->
      Alternera.Plugin.Host.resolve(:error, false)
    end

    assert Application.fetch_env!(:alternera_plugin_sdk, :host) == PluginHost
    assert Alternera.Plugin.Host.impl() == PluginHost
  end

  test "a reference is {{NAME}} or {{secret.NAME}}" do
    assert Host.tenant_var_references?("a {{NAME}} b")
    assert Host.tenant_var_references?("{{secret.NAME}}")
    refute Host.tenant_var_references?("{{lower}} ${var.a}")
  end

  test "a plain reference resolves and the text around it goes through literal" do
    assert Host.resolve_tenant_vars!("a {{KEY}} b", %{"KEY" => "v"}, [], &String.upcase/1) ==
             "A v B"
  end

  test "a variable's value is not read as a template" do
    assert Host.resolve_tenant_vars!("{{KEY}}", %{"KEY" => "${path}"}, [], &String.upcase/1) ==
             "${path}"
  end

  test "a plain reference the map does not hold raises" do
    for scope <- [%{}, nil] do
      assert_raise UnresolvedVariableError, "variable {{NOPE}} is not defined", fn ->
        Host.resolve_tenant_vars!("{{NOPE}}", scope, [], & &1)
      end
    end
  end

  test "a secret reference stays as written, and raises where secrets are refused" do
    assert Host.resolve_tenant_vars!("{{secret.KEY}}", %{}, [], & &1) == "{{secret.KEY}}"

    assert_raise UnresolvedVariableError, fn ->
      Host.resolve_tenant_vars!("{{secret.KEY}}", %{}, [allow_secret?: false], & &1)
    end
  end

  test "the limits are the proxy's defaults" do
    assert Host.in_memory_hold_max_bytes() == Defaults.in_memory_hold_max_bytes()
    assert Host.inline_threshold_bytes() == Defaults.body_inline_threshold_bytes()
    assert Host.read_timeout_ms(nil) == Defaults.pool_defaults()[:read_timeout_ms]
    assert Host.script_cache_max_entries(nil) == Defaults.script_cache_max_entries()
  end

  test "it answers every host call the proxy's host does" do
    # function_exported?/3 does not load a module: when this test runs
    # before any other in the file has called Host, it would see none.
    Code.ensure_loaded!(Host)

    for {name, arity} <- Plugin.Host.behaviour_info(:callbacks) do
      assert function_exported?(Host, name, arity), "#{name}/#{arity}"
    end
  end

  test "a tenant variable reads as a reference does" do
    assert Host.tenant_var_value(:plain, "KEY", %{"KEY" => "v"}, []) == {:ok, "v"}
    assert {:error, _message} = Host.tenant_var_value(:plain, "NOPE", nil, [])
    assert Host.tenant_var_value(:secret, "KEY", nil, []) == {:ok, "{{secret.KEY}}"}
    assert {:error, _message} = Host.tenant_var_value(:secret, "KEY", nil, allow_secret?: false)
  end

  test "resource records are the ones stubbed in the calling process" do
    assert {:error, :unknown_resource} = Host.resource_get("t", "finance.vat_code", "SE25")

    Plugin.Test.stub_resources(%{"finance.vat_code" => %{"SE25" => %{"code" => "SE25"}}})

    assert {:ok, %{"code" => "SE25"}} = Host.resource_get("t", "finance.vat_code", "SE25")
    assert :not_found = Host.resource_get("t", "finance.vat_code", "NOPE")
  end

  test "a store lives in the calling process" do
    assert :miss = Host.store_get("t", "s", "k")
    assert :ok = Host.store_put("t", "s", "k", 1, [])
    assert {:error, :store_key_exists} = Host.store_put("t", "s", "k", 2, if_absent: true)
    assert {:ok, %{value: 1}} = Host.store_get("t", "s", "k")
    assert {:ok, 3, %{created: false}} = Host.store_update("t", "s", "k", {:increment, 2}, [])

    assert {:ok, 4, %{created: false}} =
             Host.store_update("t", "s", "k", {:increment, 1}, dry_run?: true)

    assert {:ok, [%{key: "k", value: 3}], %{truncated: false}} = Host.store_entries("t", "s", [])
    assert {:ok, true} = Host.store_delete("t", "s", "k", dry_run?: true)
    assert {:ok, true} = Host.store_delete("t", "s", "k", [])
    assert {:error, :store_key_not_found} = Host.store_update("t", "s", "k", {:replace, 1}, [])

    assert {:ok, 1, %{created: true}} =
             Host.store_update("t", "s", "k", {:increment, 1}, create_if_missing: true)
  end

  test "a store's name, its values, its secrecy and a cache's entry" do
    assert Host.store_valid_name?("tokens.v1")
    refute Host.store_valid_name?("no spaces")
    assert Host.store_plain?(%{"a" => [1, "b", nil]})
    refute Host.store_plain?(%{a: 1})
    refute Host.store_secret?("t", "s")
    Alternera.Plugin.Test.secret_store("t", "s")
    assert Host.store_secret?("t", "s")

    :ok = Host.store_put("t", "c", "entry", 1, [])
    context = %{tenant_id: "t"}

    assert {:ok, %{deleted: true, key: "entry"}} =
             Host.store_invalidate(context, %{store: "c", key: "entry"}, %{}, [])

    assert {:ok, %{deleted: false}} =
             Host.store_invalidate(context, %{store: "c", key: "entry"}, %{}, [])

    assert {:error, :store_no_cache} = Host.store_invalidate(context, nil, %{}, [])

    :ok = Host.store_put("t", "s", "entry", 1, [])

    assert {:ok, %{deleted: true, key: "[secret]"}} =
             Host.store_invalidate(context, %{store: "s", key: "entry"}, %{}, [])
  end

  test "a cache lives in the calling process, and flushes past its limit" do
    assert :miss = Cache.get("c", :a)
    assert :built = Cache.fetch("c", :a, fn -> :built end)
    assert {:ok, :built} = Cache.get("c", :a)
    assert :built = Cache.fetch("c", :a, fn -> flunk("kept, not built again") end)

    assert :ok = Cache.put("small", :a, 1, max_entries: 2)
    assert :ok = Cache.put("small", :b, 2, max_entries: 2)
    assert :ok = Cache.put("small", :c, 3, max_entries: 2)
    assert :miss = Cache.get("small", :a)
    assert {:ok, 3} = Cache.get("small", :c)
  end

  test "an error's map has string keys" do
    assert Host.error_map(%{type: "boom"}) == %{"type" => "boom"}
  end

  test "an unresolved reference is the step's failure under Plugin.Test.run" do
    context = Plugin.Test.context(%{vars: nil})

    assert {:error, "unresolved_variable", _message} =
             Plugin.Test.run(Resolves, :request, %{}, [], context)
  end

  test "credentials come from the stub, none without one" do
    assert {:error, "no credentials are stubbed" <> _} =
             Host.authorization(%{}, "https://a.test/", nil)

    Plugin.Test.stub_authorization(fn _context, "https://a.test/", _request_url ->
      {:ok, %{value: "Bearer t", profile: "A", directives: %{}, outbound_us: 0}}
    end)

    assert {:ok, %{value: "Bearer t"}} = Host.authorization(%{}, "https://a.test/", nil)
  end

  test "the client is the one signed in, anonymous without one; a signature names its claims" do
    assert Host.client_claims(%{}, "orders", 60) == :anonymous

    Plugin.Test.sign_in("user-1")

    assert {:ok, %{"sub" => "user-1", "aud" => "orders"} = claims} =
             Host.client_claims(%{}, "orders", 60)

    assert {:ok, "test-assertion." <> text} = Host.sign_client_identity(%{}, claims)
    assert text =~ "sub=user-1"

    Plugin.Test.sign_in(nil)
    assert Host.client_claims(%{}, "orders", 60) == :anonymous
  end
end
