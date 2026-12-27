// Metro watches `clients/shared` (shared TypeScript across clients) and
// `apps` (product views outside the bare mobile shell) and resolves packages
// from `clients/mobile/node_modules`. Set `HELYX_APP_ENTRY` to bundle a
// product entry instead of the bare shell.

const path = require("path");
const { getDefaultConfig } = require("expo/metro-config");

const config = getDefaultConfig(__dirname);
config.watchFolders = [
  ...(config.watchFolders ?? []),
  path.resolve(__dirname, "../shared"),
  path.resolve(__dirname, "../../apps"),
];
config.resolver.nodeModulesPaths = [
  ...(config.resolver.nodeModulesPaths ?? []),
  path.resolve(__dirname, "node_modules"),
];

const appEntry = process.env.HELYX_APP_ENTRY;
const target = appEntry ? path.resolve(__dirname, appEntry) : null;
if (target) {
  config.watchFolders = [...config.watchFolders, path.dirname(target)];
}

const indexFile = path.resolve(__dirname, "index.ts");
const mobileShellPrefix = "@helyx/mobile-shell/";
const mobileShellRoot = path.resolve(__dirname, "src");
const upstream = config.resolver.resolveRequest;
config.resolver.resolveRequest = (context, moduleName, platform) => {
  if (target && moduleName === "./src/App" && context.originModulePath === indexFile) {
    return { type: "sourceFile", filePath: target };
  }
  if (moduleName.startsWith(mobileShellPrefix)) {
    const mapped = path.join(mobileShellRoot, moduleName.slice(mobileShellPrefix.length));
    return upstream
      ? upstream(context, mapped, platform)
      : context.resolveRequest(context, mapped, platform);
  }
  return upstream
    ? upstream(context, moduleName, platform)
    : context.resolveRequest(context, moduleName, platform);
};

module.exports = config;
