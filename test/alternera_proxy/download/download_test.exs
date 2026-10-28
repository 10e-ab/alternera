defmodule AlterneraProxy.DownloadTest do
  @moduledoc """
  Unit tests for the `AlterneraProxy.Download` facade (037): which protocols
  exist, how a protocol maps onto the tenant's protocol setting, and whether
  this deployment can run the suite at all.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Download

  describe "protocols" do
    test "exactly the two legs the suite exercises" do
      assert Download.protocols() == ["http1", "http2"]
    end

    test "recognises its own protocols and nothing else" do
      assert Download.protocol?("http1")
      assert Download.protocol?("http2")
      refute Download.protocol?("both")
      refute Download.protocol?("h2c")
      refute Download.protocol?("")
    end

    test "http1 configures the tenant for HTTPS, not cleartext" do
      # Maven Central is HTTPS-only: a cleartext-only tenant refuses the TLS
      # inbound and the run records zero exchanges. This mapping is the fix
      # for that bug, not a preference.
      assert Download.tenant_protocol("http1") == "https"
      assert Download.tenant_protocol("http2") == "http2"
    end
  end

  describe "report naming" do
    test "the prefix is what the worker scans the reports directory for" do
      assert Download.report_prefix("http1") == "download_http1_"
      assert Download.report_prefix("http2") == "download_http2_"
    end

    test "report filenames start with the prefix and are JSON" do
      name = Download.report_filename("http1", ~U[2026-09-05 20:14:03Z])

      assert String.starts_with?(name, "download_http1_")
      assert String.ends_with?(name, ".json")
    end

    test "reports live beside the suite under the project root" do
      assert Download.reports_dir("/app") == "/app/download_test/reports"
    end
  end

  describe "availability" do
    test "a project root without the suite is unavailable, and says so" do
      root = Path.join(System.tmp_dir!(), "no_suite_#{System.unique_integer([:positive])}")
      File.mkdir_p!(root)
      on_exit(fn -> File.rm_rf(root) end)

      refute Download.suite_available?(root)
      assert Download.unavailable_reason(root) =~ "download_test"
    end

    test "docker is a hard prerequisite and its absence names itself" do
      # The suite runs Maven in a sidecar; without docker there is no Maven.
      if Download.docker_available?() do
        assert Download.prerequisites_met?(project_root()) ==
                 Download.suite_available?(project_root())
      else
        refute Download.prerequisites_met?(project_root())
        assert Download.unavailable_reason(project_root()) =~ "docker"
      end
    end

    test "this checkout ships the suite" do
      assert Download.suite_available?(project_root())
    end
  end

  defp project_root, do: File.cwd!()
end
