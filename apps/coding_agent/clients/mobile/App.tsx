import { HelyxApp, type ProductLoader } from "../../../../clients/mobile/src/App";

// Lazy require inside the loader keeps product evaluation after `ota.boot(true)`
// so a broken OTA product bundle trips safe mode instead of crashing before boot.
const loadCodingAgent: ProductLoader = (store) => {
  // eslint-disable-next-line @typescript-eslint/no-require-imports
  const mod = require("./index") as Partial<typeof import("./index")>;
  if (!Array.isArray(mod.PRODUCTS) || typeof mod.bootCodingAgent !== "function") {
    throw new Error("coding_agent module did not export PRODUCTS and bootCodingAgent");
  }
  const { PRODUCTS, bootCodingAgent } = mod;
  return {
    products: PRODUCTS,
    boot: () => bootCodingAgent(store),
  };
};

export default function CodingAgentApp() {
  return <HelyxApp loadProducts={loadCodingAgent} />;
}
