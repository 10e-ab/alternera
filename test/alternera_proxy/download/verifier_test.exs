defmodule AlterneraProxy.Download.VerifierTest do
  @moduledoc """
  Unit tests for `AlterneraProxy.Download.Verifier` (037) — the pure half of a
  download run: hash every artifact in the direct and proxied Maven
  repositories, classify the differences, and shape the report contract in
  specs/037-observatory-download-runs/contracts/download_report.md.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Download.Verifier

  setup do
    root = Path.join(System.tmp_dir!(), "download_verifier_#{System.unique_integer([:positive])}")
    direct = Path.join(root, "direct")
    proxy = Path.join(root, "proxy")
    File.mkdir_p!(direct)
    File.mkdir_p!(proxy)
    on_exit(fn -> File.rm_rf(root) end)
    %{direct: direct, proxy: proxy}
  end

  defp write(dir, rel, content) do
    path = Path.join(dir, rel)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
    path
  end

  defp write_both(%{direct: direct, proxy: proxy}, rel, content) do
    write(direct, rel, content)
    write(proxy, rel, content)
  end

  describe "compare/2 — identical repositories" do
    test "every artifact matching is a clean summary with no failures", ctx do
      write_both(ctx, "org/jruby/jruby-complete/9.4.5.0/jruby-complete-9.4.5.0.jar", "jar-bytes")
      write_both(ctx, "org/jruby/jruby-complete/9.4.5.0/jruby-complete-9.4.5.0.pom", "pom")

      assert {:ok, result} = Verifier.compare(ctx.direct, ctx.proxy)

      assert result.total_files == 2
      assert result.matching_files == 2
      assert result.missing_files == 0
      assert result.unexpected_files == 0
      assert result.mismatched_files == 0
      assert result.failures == []
      # Bytes are counted from the DIRECT set: it is the baseline, and a
      # proxied set that lost a file must not shrink the reported total.
      assert result.total_bytes == byte_size("jar-bytes") + byte_size("pom")
    end

    test "total_files is matching plus every failure class", ctx do
      write_both(ctx, "a.jar", "same")
      write(ctx.direct, "gone.jar", "only-direct")
      write(ctx.proxy, "extra.jar", "only-proxy")
      write(ctx.direct, "differs.jar", "one")
      write(ctx.proxy, "differs.jar", "two")

      assert {:ok, result} = Verifier.compare(ctx.direct, ctx.proxy)

      assert result.total_files == 4
      assert result.matching_files == 1
      assert result.missing_files == 1
      assert result.unexpected_files == 1
      assert result.mismatched_files == 1

      assert result.total_files ==
               result.matching_files + result.missing_files + result.unexpected_files +
                 result.mismatched_files
    end
  end

  describe "compare/2 — classification" do
    test "a file absent from the proxied repository is missing", ctx do
      write(ctx.direct, "org/x/lost.jar", "content")

      assert {:ok, %{failures: [failure]}} = Verifier.compare(ctx.direct, ctx.proxy)

      assert failure.file == "org/x/lost.jar"
      assert failure.reason == :missing
      assert is_binary(failure.direct_hash)
      assert failure.proxy_hash == nil
    end

    test "a file only in the proxied repository is unexpected", ctx do
      write(ctx.proxy, "org/x/ghost.jar", "content")

      assert {:ok, %{failures: [failure]}} = Verifier.compare(ctx.direct, ctx.proxy)

      assert failure.file == "org/x/ghost.jar"
      assert failure.reason == :unexpected
      assert failure.direct_hash == nil
      assert is_binary(failure.proxy_hash)
    end

    test "differing content is a hash mismatch carrying both hashes", ctx do
      write(ctx.direct, "org/x/corrupt.jar", "good bytes")
      write(ctx.proxy, "org/x/corrupt.jar", "bad bytes")

      assert {:ok, %{failures: [failure]}} = Verifier.compare(ctx.direct, ctx.proxy)

      assert failure.reason == :hash_mismatch
      assert failure.direct_hash == sha256("good bytes")
      assert failure.proxy_hash == sha256("bad bytes")
      refute failure.direct_hash == failure.proxy_hash
    end

    test "hashes are lowercase hex sha256 of the file's bytes", ctx do
      write_both(ctx, "a.jar", "hash me")
      assert {:ok, result} = Verifier.compare(ctx.direct, ctx.proxy)
      assert result.matching_files == 1
      # The digest itself is pinned through a mismatch, where it is reported.
      write(ctx.proxy, "b.jar", "hash me")
      assert {:ok, %{failures: [%{proxy_hash: hash}]}} = Verifier.compare(ctx.direct, ctx.proxy)
      assert hash == sha256("hash me")
      assert hash == String.downcase(hash)
    end
  end

  describe "compare/2 — Maven bookkeeping exclusions (FR-019)" do
    test "origin-recording files are never compared", ctx do
      write_both(ctx, "a.jar", "same")
      # These legitimately differ between a direct and a proxied download.
      write(ctx.direct, "org/x/_remote.repositories", "central=")
      write(ctx.proxy, "org/x/_remote.repositories", "central-mirror=")
      write(ctx.direct, "org/x/jruby-9.4.5.0.pom.lastUpdated", "1")
      write(ctx.proxy, "org/x/resolver-status.properties", "2")

      assert {:ok, result} = Verifier.compare(ctx.direct, ctx.proxy)

      assert result.total_files == 1
      assert result.matching_files == 1
      assert result.failures == []
    end

    test "excluded_patterns/0 is what the report advertises", _ctx do
      assert "_remote.repositories" in Verifier.excluded_patterns()
      assert "*.lastUpdated" in Verifier.excluded_patterns()
      assert "resolver-status.properties" in Verifier.excluded_patterns()
    end
  end

  describe "compare/2 — refusals" do
    test "a missing directory is an error, not an empty comparison", ctx do
      assert {:error, {:missing_directory, _}} =
               Verifier.compare(Path.join(ctx.direct, "nope"), ctx.proxy)

      assert {:error, {:missing_directory, _}} =
               Verifier.compare(ctx.direct, Path.join(ctx.proxy, "nope"))
    end

    test "an unreadable artifact is an error, never a silent match", ctx do
      write_both(ctx, "a.jar", "same")
      path = write(ctx.proxy, "locked.jar", "secret")
      write(ctx.direct, "locked.jar", "secret")
      File.chmod!(path, 0o000)

      result = Verifier.compare(ctx.direct, ctx.proxy)

      # Running as root defeats the chmod; only assert when the read really failed.
      case File.read(path) do
        {:error, _} -> assert {:error, {:unreadable, _, _}} = result
        {:ok, _} -> assert {:ok, _} = result
      end
    end
  end

  describe "build_report/2" do
    test "a clean comparison renders the contract's pass shape", ctx do
      write_both(ctx, "a.jar", "same")
      {:ok, comparison} = Verifier.compare(ctx.direct, ctx.proxy)

      report =
        Verifier.build_report(comparison,
          protocol: "http1",
          runner: "maven:3-eclipse-temurin-21",
          artifact_set: "org.jruby:jruby-complete:9.4.5.0",
          target: %{"proxy_host" => "127.0.0.1", "proxy_port" => 8888, "auth" => "basic"},
          started_at: ~U[2026-09-05 20:14:03.221Z],
          finished_at: ~U[2026-09-05 20:19:48.905Z],
          direct_duration_ms: 41_220,
          proxy_duration_ms: 48_930
        )

      assert report["schema"] == 1
      assert report["protocol"] == "http1"
      assert report["status"] == "completed"
      assert report["error"] == nil
      assert report["result"] == "pass"
      assert report["runner"] == "maven:3-eclipse-temurin-21"
      assert report["summary"]["total_files"] == 1
      assert report["summary"]["matching_files"] == 1
      assert report["performance"]["direct_duration_ms"] == 41_220
      assert report["performance"]["proxy_duration_ms"] == 48_930
      assert report["excluded_patterns"] == Verifier.excluded_patterns()
      assert report["failures"] == []
      assert report["started_at"] == "2026-09-05T20:14:03.221Z"
    end

    test "failures render with string keys and a null hash on the absent side", ctx do
      write(ctx.direct, "org/x/lost.jar", "content")
      {:ok, comparison} = Verifier.compare(ctx.direct, ctx.proxy)

      report = Verifier.build_report(comparison, protocol: "http2")

      assert report["result"] == "fail"
      assert [failure] = report["failures"]
      assert failure["file"] == "org/x/lost.jar"
      assert failure["reason"] == "missing"
      assert is_binary(failure["direct_hash"])
      assert failure["proxy_hash"] == nil
    end

    test "overhead is a percentage of the direct run, rounded to one decimal", _ctx do
      assert Verifier.overhead_pct(1000, 1187) == 18.7
      assert Verifier.overhead_pct(1000, 1000) == 0.0
    end

    test "overhead may be negative and is NOT clamped", _ctx do
      # A warm proxy really can beat a cold direct run; clamping would hide it.
      assert Verifier.overhead_pct(1000, 800) == -20.0
    end

    test "a zero-length direct run reports zero overhead rather than dividing by zero" do
      assert Verifier.overhead_pct(0, 500) == 0.0
    end
  end

  describe "error_report/1" do
    test "renders the contract's error shape with no result field to misread" do
      report =
        Verifier.error_report(
          protocol: "http1",
          error: "Direct download failed: Maven Central unreachable",
          started_at: ~U[2026-09-05 20:14:03.221Z],
          finished_at: ~U[2026-09-05 20:15:00.000Z]
        )

      assert report["schema"] == 1
      assert report["status"] == "error"
      assert report["error"] =~ "Maven Central unreachable"
      # FR-018: an impossible comparison must never look like a passed or a
      # failed one.
      refute Map.has_key?(report, "result")
      assert report["failures"] == []
    end
  end

  defp sha256(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
end
