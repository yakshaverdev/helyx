# One Credo run from the root covers plugins/* and the apps too; they
# have no config of their own.
%{
  configs: [
    %{
      name: "default",
      strict: true,
      files: %{
        included: ["lib/", "test/", "plugins/", "cli/", "apps/"],
        excluded: [~r"/_build/", ~r"/_build_burrito/", ~r"/deps/", ~r"/deps_burrito/", ~r"/tmp/"]
      },
      checks: %{
        extra: [
          # Test exception fixtures are named for the message they produce.
          {Credo.Check.Consistency.ExceptionNames,
           files: %{excluded: ["test/", "plugins/bundled/test/"]}}
        ],
        disabled: [
          # In Helyx.Core the alias for Helyx.Core.Plugins would expand inside
          # Module.concat(name, Plugins) and silently rename the registry.
          {Credo.Check.Design.AliasUsage, []}
        ]
      }
    }
  ]
}
