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
if (appEntry) {
  const target = path.resolve(__dirname, appEntry);
  const indexFile = path.resolve(__dirname, "index.ts");
  const upstream = config.resolver.resolveRequest;
  config.resolver.resolveRequest = (context, moduleName, platform) => {
    if (moduleName === "./src/App" && context.originModulePath === indexFile) {
      return { type: "sourceFile", filePath: target };
    }
    return upstream
      ? upstream(context, moduleName, platform)
      : context.resolveRequest(context, moduleName, platform);
  };
}

module.exports = config;
