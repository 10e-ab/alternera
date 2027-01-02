defmodule Alternera.Proxy.NodeSnapshotTest do
  @moduledoc "The file a node starts from without its database: when it is written, and when it is used."
  # async: false — the offline mode's snapshot, the vault's key, the node's
  # health check, its copy of the sign-ins and what it started from are global.
  use Alternera.DataCase, async: false

  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]
  import Alternera.OutageHelpers

  import Alternera.ReverseProxyTestHelpers,
    only: [
      create_reverse_site!: 2,
      create_reverse_tenant!: 0,
      create_server_certificate!: 2,
      put_reverse_proxy_config: 1
    ]

  import Alternera.TenantVarFixtures
  import Alternera.TestHelpers
  import ExUnit.CaptureLog

  alias Alternera.Application.WithoutDatabase
  alias Alternera.DatabaseOfflineMode
  alias Alternera.KeptReads
  alias Alternera.ObanRepo
  alias Alternera.Pipelines.Evaluator
  alias Alternera.Proxy.Authenticator
  alias Alternera.Proxy.DatabaseHealth
  alias Alternera.Proxy.NodeSnapshot
  alias Alternera.Proxy.RecordingSpool.Replayer
  alias Alternera.Proxy.SealedTerm
  alias Alternera.Proxy.SignInCopy
  alias Alternera.Proxy.SignInCopy.Loader
  alias Alternera.Proxy.SiteCache
  alias Alternera.Repo
  alias Alternera.SettingsCache
  alias Alternera.Testing.TestsRuntime
  alias Alternera.Testing.VariableSubstitutor

  @globals [
    {:installation_settings},
    {:plugin_switches},
    {:trust_store},
    {:tenant_settings},
    {:usage_plans},
    {:client_certificates},
    {:client_identities}
  ]

  setup do
    answers = start_health_check()
    for module <- [SignInCopy, Loader, KeptReads], do: raise_module_level(module, :error)
    raise_module_level(NodeSnapshot, :warning)

    directory =
      Path.join(System.tmp_dir!(), "node-snapshot-#{System.unique_integer([:positive])}")

    source = {NodeSnapshot, :source}

    on_exit(fn ->
      :persistent_term.erase(source)
      :persistent_term.erase({NodeSnapshot, :warmed})
      :persistent_term.erase({WithoutDatabase, :back})
      KeptReads.keep(false)
      Repo.wait_for_connection(true)
      File.rm_rf!(directory)
    end)

    tenant = create_tenant()
    %{tenant: tenant, answers: answers, path: Path.join(directory, "node.start")}
  end

  # The node's own loaders refill these within a minute.
  defp keep_globals do
    for scope <- @globals, do: KeptReads.read(scope, fn -> Repo.read_sql("SELECT 1", []) end)
  end

  defp start_writer(ctx, opts \\ []),
    do: start_supervised!({NodeSnapshot, [path: ctx.path, name: :writer] ++ opts}, id: :writer)

  defp saved(ctx) do
    turn_on()
    keep_globals()
    Loader.warm_tenants()
    writer = start_writer(ctx)
    :ok = NodeSnapshot.save(writer)
    writer
  end

  # As a node that has just started: what it held is gone.
  defp start_again(ctx, opts) do
    stop_supervised(:writer)
    KeptReads.keep(false)
    KeptReads.keep(true)
    SignInCopy.clear()
    VariableSubstitutor.invalidate_cache(ctx.tenant.id)
    NodeSnapshot.take_up([path: ctx.path] ++ opts)
  end

  test "nothing is written before everything has been read", ctx do
    turn_on()
    writer = start_writer(ctx)
    :ok = NodeSnapshot.save(writer)
    refute File.exists?(ctx.path)

    keep_globals()
    :ok = NodeSnapshot.save(writer)
    refute File.exists?(ctx.path)

    Loader.warm_tenants()
    :ok = NodeSnapshot.save(writer)
    assert File.exists?(ctx.path)
  end

  test "the file is readable by its owner only, and says nothing without the key", ctx do
    create_client(ctx.tenant, %{display_name: "someone-in-the-file"})
    saved(ctx)
    assert %{mode: mode} = File.stat!(ctx.path)
    assert Bitwise.band(mode, 0o777) == 0o600
    refute File.read!(ctx.path) =~ "someone-in-the-file"
  end

  test "it is written again only when something changed", ctx do
    writer = saved(ctx)
    before = File.read!(ctx.path)
    :ok = NodeSnapshot.save(writer)
    assert File.read!(ctx.path) == before

    client = create_client(ctx.tenant)
    Loader.settle()
    assert SignInCopy.client(client.id)
    :ok = NodeSnapshot.save(writer)
    refute File.read!(ctx.path) == before
  end

  test "a node without its database lets a client in from the file", ctx do
    client = create_client(ctx.tenant)
    saved(ctx)
    go_offline(ctx)

    log =
      capture_log(fn ->
        assert {:snapshot, %DateTime{}} = start_again(ctx, answers?: fn -> false end)
      end)

    assert log =~ "starting from this node's file"
    assert NodeSnapshot.started_without_database?()
    assert DatabaseHealth.offline?()
    Authenticator.forget_client(client.id)

    basic = Base.encode64("#{client.username}:#{client.__metadata__.plaintext_password}")
    headers = %{"proxy-authorization" => "Basic " <> basic}
    assert {:ok, _client_id, _signed_in} = Authenticator.authenticate(headers, "198.51.100.7")
  end

  test "with the database there, or without a file, the database is what it starts from", ctx do
    assert NodeSnapshot.take_up(path: ctx.path, answers?: fn -> false end) == :database
    saved(ctx)
    assert start_again(ctx, answers?: fn -> true end) == :database
    refute SignInCopy.loaded?()
    refute NodeSnapshot.started_without_database?()
  end

  test "a file of another version is not used", ctx do
    saved(ctx)
    held = ctx.path |> SealedTerm.read("the test's") |> :erlang.binary_to_term()

    :ok =
      SealedTerm.save(ctx.path, :erlang.term_to_binary(%{held | version: "0.0.1"}), "a test's")

    log =
      capture_log(fn -> assert start_again(ctx, answers?: fn -> false end) == :database end)

    assert log =~ "written by version 0.0.1"
  end

  test "the mode turned off takes the file away", ctx do
    writer = saved(ctx)
    DatabaseOfflineMode.put(DatabaseOfflineMode.defaults())
    _handled = :sys.get_state(writer)
    refute File.exists?(ctx.path)
  end

  test "what waited for the database starts once, when it is back", ctx do
    saved(ctx)
    test = self()
    go_offline(ctx)
    capture_log(fn -> start_again(ctx, answers?: fn -> false end) end)
    start_writer(ctx, on_back: fn -> send(test, :back) end)
    refute_received :back

    # Without the trial batch of a replay the database counts as read-only.
    start_supervised!({Replayer, ready: &{:buffers, &1}})

    capture_log(fn ->
      come_back(ctx)
      assert_receive :back, 5_000
    end)

    refute_receive :back, 100
  end

  test "a site's certificate is kept before anybody has connected to the site", ctx do
    put_reverse_proxy_config(enabled: true)
    tenant = create_reverse_tenant!()
    {certificate, _files} = create_server_certificate!(tenant, hostname: "shop.example.test")

    create_reverse_site!(tenant,
      hostname: "shop.example.test",
      server_certificate_id: certificate.id,
      answer_only: true
    )

    turn_on()
    SiteCache.refresh()
    on_exit(fn -> SiteCache.invalidate_cert(certificate.id) end)
    assert KeptReads.kept?({:sites})
    assert KeptReads.kept?({:server_certificate, tenant.id, certificate.id})

    SiteCache.invalidate_cert(certificate.id)
    go_offline(ctx)
    Repo.delete_all("reverse_site_hostnames")
    Repo.delete_all("reverse_sites")
    Repo.delete_all("server_certificates")
    assert {:ok, _options} = SiteCache.cert_options(certificate.id, tenant.id)
  end

  test "what the caches held is read again once they are forgotten", ctx do
    variable = create_variable(ctx.tenant.id, "COLOUR", "sky")
    turn_on()
    Loader.warm_tenants()
    colour = fn -> ctx.tenant.id |> VariableSubstitutor.load_variables(nil) |> inspect() end
    assert colour.() =~ "sky"

    # As another node changed it while this one could not hear of it.
    Repo.query!("UPDATE variables SET value = 'orange' WHERE id = $1", [
      Ecto.UUID.dump!(variable.id)
    ])

    assert colour.() =~ "sky"
    Loader.forget_tenants()
    assert colour.() =~ "orange"
  end

  test "what did not start is started again", ctx do
    go_offline_after_save(ctx)
    test = self()
    tries = :counters.new(1, [])

    on_back = fn ->
      :counters.add(tries, 1, 1)
      send(test, {:try, :counters.get(tries, 1)})

      case :counters.get(tries, 1) do
        1 -> {:error, :not_yet}
        2 -> exit(:lost_again)
        _third -> :ok
      end
    end

    start_writer(ctx, on_back: on_back, again_ms: 10)
    start_supervised!({Replayer, ready: &{:buffers, &1}})

    log =
      capture_log(fn ->
        come_back(ctx)
        assert_receive {:try, 3}, 10_000
      end)

    assert log =~ ":not_yet"
    assert log =~ ":lost_again"
    refute_receive {:try, 4}, 2_500
  end

  defp go_offline_after_save(ctx) do
    saved(ctx)
    go_offline(ctx)
    capture_log(fn -> start_again(ctx, answers?: fn -> false end) end)
  end

  test "a file that could not be written is not said to be current", ctx do
    writer = saved(ctx)
    old = ~U[2027-01-01 10:00:00Z]
    File.touch!(ctx.path, DateTime.to_unix(old))
    # A directory in the way of the file that is renamed into place.
    File.mkdir_p!(ctx.path <> ".new/in the way")
    create_client(ctx.tenant)
    Loader.settle()
    :ok = NodeSnapshot.save(writer)
    # As five minutes later.
    :sys.replace_state(writer, &%{&1 | touched: &1.touched - 400_000})
    :ok = NodeSnapshot.save(writer)
    assert File.stat!(ctx.path, time: :posix).mtime == DateTime.to_unix(old)

    File.rm_rf!(ctx.path <> ".new")
    :sys.replace_state(writer, &%{&1 | write_at: &1.touched})
    before = File.read!(ctx.path)
    :ok = NodeSnapshot.save(writer)
    refute File.read!(ctx.path) == before
    assert File.stat!(ctx.path, time: :posix).mtime > DateTime.to_unix(old)
  end

  test "a session ended or a client turned off in an outage changes the copy's number", ctx do
    client = create_client(ctx.tenant)
    saved(ctx)
    version = SignInCopy.version()
    :ok = SignInCopy.note(%{kind: :signed_out, jti: "a-session"})
    assert SignInCopy.version() > version

    version = SignInCopy.version()
    :ok = SignInCopy.note(%{kind: :taken, of: {:client, client.id}})
    assert SignInCopy.version() > version
  end

  test "the code of the environments' and the clients' versions is kept too", ctx do
    turn_on()
    id = ctx.tenant.id
    client = create_client(ctx.tenant)

    Repo.query!("UPDATE clients SET mock_version = 4 WHERE id = $1", [Ecto.UUID.dump!(client.id)])
    :ok = SignInCopy.changed({:client, client.id})
    Loader.settle()
    assert SignInCopy.test_versions(id) == [mock: 4]
    TestsRuntime.warm(id)
    assert KeptReads.kept?({:compiled_tests, id, :mock, 4})
    assert KeptReads.kept?({:tests_enabled, id})

    Evaluator.warm(id, [7])
    assert KeptReads.kept?({:compiled_pipelines, id, 7})
    Evaluator.warm(id, [8])
    refute KeptReads.kept?({:compiled_pipelines, id, 7})
  end

  test "a tenant's saved settings are kept a moment later", ctx do
    turn_on()
    SettingsCache.keep_rows()
    version = KeptReads.version()

    Repo.query!("UPDATE tenants SET name = 'Renamed' WHERE id = $1", [
      Ecto.UUID.dump!(ctx.tenant.id)
    ])

    SettingsCache.update_tenant_settings_sync(ctx.tenant.id, ctx.tenant)
    assert_eventually(fn -> assert KeptReads.version() > version end, timeout: 5_000)
  end

  test "the job queues are paused when the node stops without the database", ctx do
    {:ok, _} = Registry.register(Oban.Registry, {Oban, {:producer, "a test"}}, nil)
    :ok = WithoutDatabase.stopping()
    refute_received {:notification, :signal, _pause}
    assert ObanRepo.default_options(:all) == []

    saved(ctx)
    go_offline(ctx)
    on_exit(fn -> ObanRepo.wait_for_connection(true) end)
    :ok = WithoutDatabase.stopping()
    assert ObanRepo.default_options(:all) == [queue: false]
    assert_received {:notification, :signal, %{"action" => "pause", "queue" => "*"}}
  end

  test "the background jobs are left out of a start without the database" do
    :persistent_term.put({NodeSnapshot, :source}, {:snapshot, DateTime.utc_now()})
    assert WithoutDatabase.start_oban([]) == :ignore
  end
end
