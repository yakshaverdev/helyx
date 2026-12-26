import { HelyxApp, type ProductLoader } from "../../../../clients/mobile/src/App";
import { bootCodingAgent, PRODUCTS } from "./index";

const loadCodingAgent: ProductLoader = (store) => ({
  products: PRODUCTS,
  boot: () => bootCodingAgent(store),
});

export default function CodingAgentApp() {
  return <HelyxApp loadProducts={loadCodingAgent} />;
}
