defmodule AlterneraProxy.ReservedUpstreamsTest do
  @moduledoc """
  The host suffixes plugins claim (`ReservedUpstreams`,
  `Plugin.Provisional.Upstream`): what an install refuses, what a claimed name
  answers, and the SSRF guard refusing the names at every entry point.

  async: false: the claims are a VM-wide `:persistent_term`.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias AlterneraProxy.Plugin.Provisional.Upstream
  alias AlterneraProxy.ReservedUpstreams
  alias AlterneraProxy.ReservedUpstreamTestPlugin, as: TestPlugin
  alias AlterneraProxy.SsrfProtection

  defmodule BadSuffix do
    def __plugin__, do: %{id: "bad_suffix"}
    def upstream_suffix, do: ".example.com"
    def dial(_host, _port), do: {:error, :not_listening}
  end

  defmodule Overlapping do
    def __plugin__, do: %{id: "overlapping"}
    def upstream_suffix, do: ".a.sdktest.internal"
    def dial(_host, _port), do: {:error, :not_listening}
  end

  defmodule NoDial do
    def __plugin__, do: %{id: "no_dial"}
    def upstream_suffix, do: ".nodial.internal"
  end

  defmodule Malformed do
    def __plugin__, do: %{id: "malformed"}
    def upstream_suffix, do: ".malformed.internal"
    def dial(_host, _port), do: {:ok, ["127.0.0.1"]}
  end

  defmodule BadTls do
    def __plugin__, do: %{id: "bad_tls"}
    def upstream_suffix, do: ".badtls.internal"
    def dial(_host, _port), do: {:ok, [{127, 0, 0, 1}]}
    def tls(_host), do: {:ok, %{key: "secret-key-material"}}
  end

  setup do
    previous = Enum.map(ReservedUpstreams.claims(), & &1.module)
    :ok = ReservedUpstreams.install([TestPlugin])
    # The test config logs nothing; a crashing plugin's error is part of what
    # is checked here.
    Logger.put_module_level(ReservedUpstreams, :error)

    on_exit(fn ->
      Logger.delete_module_level(ReservedUpstreams)
      TestPlugin.reset()
      ReservedUpstreams.install(previous)
    end)
  end

  describe "a suffix" do
    test "sits under .internal, in lower case, with a label before it" do
      assert Upstream.valid_suffix?(".camel.internal")
      assert Upstream.valid_suffix?(".a-b.c.internal")
      refute Upstream.valid_suffix?(".internal")
      refute Upstream.valid_suffix?("camel.internal")
      refute Upstream.valid_suffix?(".Camel.internal")
      refute Upstream.valid_suffix?(".camel.example.com")
      refute Upstream.valid_suffix?(".-camel.internal")
      refute Upstream.valid_suffix?(nil)
    end
  end

  describe "an install" do
    test "refuses a suffix outside .internal" do
      assert_raise ArgumentError, ~r/claims the host suffix ".example.com"/, fn ->
        ReservedUpstreams.install([BadSuffix])
      end
    end

    test "refuses two claims where one suffix ends with the other" do
      assert_raise ArgumentError, ~r/two owners/, fn ->
        ReservedUpstreams.install([TestPlugin, Overlapping])
      end
    end

    test "refuses a claim without dial/2" do
      assert_raise ArgumentError, ~r/exports no dial\/2/, fn ->
        ReservedUpstreams.install([NoDial])
      end
    end

    test "passes over plugins that claim nothing" do
      assert :ok = ReservedUpstreams.install([TestPlugin, AlterneraProxy.Plugins.Respond])

      assert [%{suffix: ".sdktest.internal", id: "sdk_test_upstream"}] =
               ReservedUpstreams.claims()
    end
  end

  describe "a claimed name" do
    test "is its owner's, case and trailing dot aside, and the bare suffix too" do
      assert {:ok, %{id: "sdk_test_upstream"}} = ReservedUpstreams.owner("m1.sdktest.internal")
      assert {:ok, _claim} = ReservedUpstreams.owner("M1.SDKTEST.Internal.")
      assert {:ok, _claim} = ReservedUpstreams.owner("sdktest.internal")
      assert :none = ReservedUpstreams.owner("m1.sdktest.internal.example.com")
      assert :none = ReservedUpstreams.owner("xsdktest.internal")
    end

    test "dials where its owner says, and only there" do
      TestPlugin.serve("m1.sdktest.internal", 4321)

      assert {:ok, [{127, 0, 0, 1}]} = ReservedUpstreams.dial("m1.sdktest.internal", 4321)
      assert {:ok, [{127, 0, 0, 1}]} = ReservedUpstreams.dial("m1.sdktest.internal", "4321")
      assert {:error, :not_listening} = ReservedUpstreams.dial("m1.sdktest.internal", 4322)
      assert {:error, :invalid_port} = ReservedUpstreams.dial("m1.sdktest.internal", "x")
      assert :not_reserved = ReservedUpstreams.dial("example.com", 80)
    end

    test "a dial/2 that raises, throws, exits or answers out of shape fails the call, logged" do
      for {member, logged} <- [
            raise: "the member broke",
            throw: "the_member_threw",
            exit: "the_member_exited"
          ] do
        TestPlugin.serve("m1.sdktest.internal", member)

        assert capture_log(fn ->
                 assert {:error, :plugin_failed} =
                          ReservedUpstreams.dial("m1.sdktest.internal", 80)
               end) =~ logged
      end

      ReservedUpstreams.install([Malformed])

      assert capture_log(fn ->
               assert {:error, :plugin_failed} =
                        ReservedUpstreams.dial("x.malformed.internal", 80)
             end) =~ "answered {:ok, a list holding a non-address}, not what"

      # The shape, never the content: a TLS answer may hold key material.
      ReservedUpstreams.install([BadTls])

      log =
        capture_log(fn ->
          assert {:error, :plugin_failed} = ReservedUpstreams.tls("x.badtls.internal")
        end)

      assert log =~ "answered {:ok, a map}"
      refute log =~ "secret-key-material"
    end

    test "takes its owner's TLS options, or none" do
      assert {:error, :no_certificate} = ReservedUpstreams.tls("m1.sdktest.internal")
      assert :not_reserved = ReservedUpstreams.tls("example.com")

      ReservedUpstreams.install([Malformed])
      assert {:error, :no_tls} = ReservedUpstreams.tls("x.malformed.internal")
    end
  end

  describe "the SSRF guard" do
    test "refuses a claimed name to a client, a reverse site and a site's save" do
      TestPlugin.serve("m1.sdktest.internal", 4321)
      allowlist = ["m1.sdktest.internal"]

      assert {:error, :reserved_upstream_name} =
               SsrfProtection.resolve_connection("m1.sdktest.internal", 4321,
                 allowlist: allowlist
               )

      assert {:error, :reserved_upstream_name} =
               SsrfProtection.resolve_reverse_upstream("m1.sdktest.internal", 4321,
                 allowlist: allowlist
               )

      assert {:error, :reserved_upstream_name} =
               SsrfProtection.check_reverse_upstream_literal("m1.sdktest.internal",
                 allowlist: allowlist
               )

      assert {:error, :reserved_upstream_name} =
               SsrfProtection.resolve_upstream("M1.sdktest.internal.", 4321, false, [])
    end

    test "dials a :reserved dial where the plugin says, and refuses one to any other name" do
      TestPlugin.serve("m1.sdktest.internal", 4321)

      assert {:ok, [{127, 0, 0, 1}]} =
               SsrfProtection.resolve_upstream("m1.sdktest.internal", 4321, :reserved, [])

      assert {:error, :not_reserved_upstream} =
               SsrfProtection.resolve_upstream("127.0.0.1", 4321, :reserved, [])
    end

    test "leaves every other name to the usual checks" do
      assert {:error, :loopback_address} =
               SsrfProtection.resolve_connection("127.0.0.1", 80, allowlist: [])
    end
  end
end
