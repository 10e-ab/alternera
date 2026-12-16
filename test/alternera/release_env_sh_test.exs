defmodule Alternera.ReleaseEnvShTest do
  @moduledoc """
  `rel/env.sh.eex`, rendered as `mix release` renders it and sourced by `sh`
  the way the release's start script sources it.

  The cookie `mix release` writes to `releases/COOKIE` is part of a published
  image: every installation of it holds the same one, and anyone who can pull
  the image can read it. A single node therefore makes a cookie of its own,
  and a node whose distribution port is on the network refuses to boot
  without `RELEASE_COOKIE`.
  """
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  @template Path.expand("../../rel/env.sh.eex", __DIR__)

  # What the script leaves in the variables the release script reads next.
  @report ~S"""
  . "$ENV_SH"
  printf 'cookie=%s\n' "${RELEASE_COOKIE:-}"
  printf 'node=%s\n' "${RELEASE_NODE:-}"
  printf 'distribution=%s\n' "${RELEASE_DISTRIBUTION:-}"
  printf 'epmd=%s\n' "${ERL_EPMD_ADDRESS:-}"
  printf 'aflags=%s\n' "${ERL_AFLAGS:-}"
  """

  setup %{tmp_dir: tmp_dir} do
    env_sh = Path.join(tmp_dir, "env.sh")
    File.write!(env_sh, EEx.eval_file(@template, assigns: [release: %{name: :alternera_server}]))
    root = Path.join(tmp_dir, "root")
    File.mkdir_p!(root)
    %{env_sh: env_sh, root: root}
  end

  # The release script runs under `set -e`. Only the variables named here
  # reach the script: the test's own environment must not decide the branch.
  defp source(ctx, command, env) do
    env =
      [
        {"ENV_SH", ctx.env_sh},
        {"RELEASE_ROOT", ctx.root},
        {"RELEASE_COMMAND", command},
        {"PATH", System.get_env("PATH")}
      ] ++ env

    {out, status} =
      System.cmd(
        "env",
        ["-i"] ++ Enum.map(env, fn {k, v} -> "#{k}=#{v}" end) ++ ["sh", "-e", "-c", @report],
        stderr_to_stdout: true
      )

    vars =
      for line <- String.split(out, "\n"),
          [key, value] <- [String.split(line, "=", parts: 2)],
          into: %{} do
        {key, value}
      end

    %{status: status, out: out, vars: vars}
  end

  describe "a single node" do
    test "listens on loopback under a cookie made on the first start", ctx do
      first = source(ctx, "start", [])

      assert first.status == 0, first.out
      assert first.vars["node"] == "alternera_server@127.0.0.1"
      assert first.vars["epmd"] == "127.0.0.1"
      assert first.vars["aflags"] =~ "inet_dist_use_interface {127,0,0,1}"
      assert first.vars["cookie"] =~ ~r/\A[0-9a-f]{64}\z/

      file = Path.join(ctx.root, "priv/release_cookie")
      assert File.read!(file) == first.vars["cookie"]
      assert Bitwise.band(File.stat!(file).mode, 0o077) == 0
    end

    test "keeps its cookie across starts, and rpc reads the same one", ctx do
      first = source(ctx, "start", [])
      again = source(ctx, "start", [])
      rpc = source(ctx, "rpc", [])

      assert again.vars["cookie"] == first.vars["cookie"]
      assert rpc.vars["cookie"] == first.vars["cookie"]
    end

    test "two installations get different cookies", ctx do
      other_root = Path.join(ctx.tmp_dir, "other")
      File.mkdir_p!(other_root)

      one = source(ctx, "start", [])
      two = source(%{ctx | root: other_root}, "start", [])

      assert one.vars["cookie"] != two.vars["cookie"]
    end

    test "a command that boots no node makes no cookie", ctx do
      result = source(ctx, "eval", [])

      assert result.status == 0, result.out
      assert result.vars["cookie"] == ""
      refute File.exists?(Path.join(ctx.root, "priv/release_cookie"))
    end

    test "RELEASE_COOKIE from the environment wins, and no file is written", ctx do
      result = source(ctx, "start", [{"RELEASE_COOKIE", "operators-own"}])

      assert result.vars["cookie"] == "operators-own"
      refute File.exists?(Path.join(ctx.root, "priv/release_cookie"))
    end

    test "ALTERNERA_RELEASE_COOKIE_FILE names the file", ctx do
      file = Path.join(ctx.tmp_dir, "elsewhere/cookie")
      result = source(ctx, "start", [{"ALTERNERA_RELEASE_COOKIE_FILE", file}])

      assert File.read!(file) == result.vars["cookie"]
    end

    test "where the file cannot be written it says so and still boots", ctx do
      # A directory in the file's place: neither written nor read as a cookie.
      blocked = Path.join(ctx.tmp_dir, "not-a-directory")
      File.write!(blocked, "")

      result =
        source(ctx, "start", [{"ALTERNERA_RELEASE_COOKIE_FILE", Path.join(blocked, "cookie")}])

      assert result.status == 0, result.out
      assert result.out =~ "could not write a distribution cookie"
      assert result.vars["cookie"] == ""
    end
  end

  describe "a cookie file it finds" do
    test "one it cannot read: every command warns and carries on", ctx do
      file = Path.join(ctx.root, "priv/release_cookie")
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, "someone-elses")
      File.chmod!(file, 0o000)
      on_exit(fn -> File.chmod(file, 0o600) end)

      # Root reads any file; the case only exists for another user.
      if File.read(file) == {:error, :eacces} do
        for command <- ["start", "rpc", "eval"] do
          result = source(ctx, command, [])

          assert result.status == 0, "#{command}: #{result.out}"
          assert result.out =~ "cannot read the distribution cookie"
          assert result.vars["cookie"] == ""
        end
      end
    end

    test "one already there is used as it is", ctx do
      file = Path.join(ctx.root, "priv/release_cookie")
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, "first-start")
      File.chmod!(file, 0o600)

      result = source(ctx, "start", [])

      assert result.vars["cookie"] == "first-start"
      assert File.read!(file) == "first-start"
      assert Path.wildcard(file <> ".*") == []
    end
  end

  describe "a node whose distribution port is on the network" do
    test "refuses to boot without RELEASE_COOKIE: a node the operator named", ctx do
      for command <- ["start", "start_iex", "daemon", "daemon_iex"] do
        result = source(ctx, command, [{"RELEASE_NODE", "alternera_server@10.0.0.5"}])

        assert result.status == 1, "#{command}: #{result.out}"
        assert result.out =~ "RELEASE_COOKIE is not set"
      end
    end

    test "refuses to boot without RELEASE_COOKIE: RELEASE_DISTRIBUTION alone", ctx do
      for distribution <- ["name", "sname"] do
        result = source(ctx, "start", [{"RELEASE_DISTRIBUTION", distribution}])

        assert result.status == 1, "#{distribution}: #{result.out}"
        assert result.out =~ "RELEASE_COOKIE is not set"
      end
    end

    test "refuses to boot without RELEASE_COOKIE: Fly", ctx do
      result =
        source(ctx, "start", [
          {"FLY_APP_NAME", "app"},
          {"FLY_IMAGE_REF", "registry/app:deployment-01ABC"},
          {"FLY_PRIVATE_IP", "fdaa::1"}
        ])

      assert result.status == 1, result.out
      assert result.out =~ "RELEASE_COOKIE is not set"
    end

    test "boots with RELEASE_COOKIE and is left on the network", ctx do
      result =
        source(ctx, "start", [
          {"RELEASE_NODE", "alternera_server@10.0.0.5"},
          {"RELEASE_COOKIE", "shared-by-the-cluster"}
        ])

      assert result.status == 0, result.out
      assert result.vars["cookie"] == "shared-by-the-cluster"
      assert result.vars["epmd"] == ""
      refute File.exists?(Path.join(ctx.root, "priv/release_cookie"))
    end

    test "other release commands carry on without a cookie", ctx do
      for command <- ["eval", "rpc", "remote", "stop"] do
        result = source(ctx, command, [{"RELEASE_NODE", "alternera_server@10.0.0.5"}])

        assert result.status == 0, "#{command}: #{result.out}"
      end
    end

    test "RELEASE_DISTRIBUTION=none needs no cookie", ctx do
      result = source(ctx, "start", [{"RELEASE_DISTRIBUTION", "none"}])

      assert result.status == 0, result.out
      assert result.vars["cookie"] == ""
    end
  end
end
