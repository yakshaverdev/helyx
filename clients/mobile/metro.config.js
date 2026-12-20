// Metro also watches `clients/shared`: the pure TypeScript that the phone
// and the desktop share. Those files import no package, so Metro needs no
// more module path.

const path = require("path");
const { getDefaultConfig } = require("expo/metro-config");

const config = getDefaultConfig(__dirname);
config.watchFolders = [...(config.watchFolders ?? []), path.resolve(__dirname, "../shared")];

module.exports = config;
