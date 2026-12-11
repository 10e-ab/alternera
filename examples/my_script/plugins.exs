# Copy to config/plugins.exs in the proxy's checkout, or run
# `mix alternera.plugin add my_script --path examples/my_script` there, which
# writes the same. The path is from the checkout's root.
%{
  deps: [{:my_script, path: "examples/my_script"}],
  plugins: [MyScript.Plugin]
}
