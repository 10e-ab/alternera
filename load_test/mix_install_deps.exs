# Single source of truth for the load test's Mix.install dependency list.
#
# Evaluated by BOTH load_test.exs (at run time) and the Dockerfile runner
# stage (to pre-warm the Mix.install cache at image build time). Mix.install
# caches by the exact dependency list, so the two call sites MUST stay
# identical — which is the whole reason this file exists. Do not inline this
# list back into load_test.exs.
[
  {:mint, "~> 1.6"},
  {:jason, "~> 1.4"},
  {:castore, "~> 1.0"},
  {:telemetry, "~> 1.0"},
  {:bandit, "~> 1.0"},
  {:plug, "~> 1.15"},
  {:x509, "~> 0.8"},
  {:websock_adapter, "~> 0.5"}
]
