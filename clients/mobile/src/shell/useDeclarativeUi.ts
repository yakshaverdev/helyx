// React hook for auto-discovering declarative `Helyx.UI` screens on Mobile.
// Calls `ui.screens` when connected and on every `"helyx.product"` change over
// `Store`'s shared `ChangesClient`, treating `unknown_op` as "no declarative screens right now"
// while keeping the subscription alive for live reloads.

import { useEffect, useMemo, useState } from "react";
import type { UiScreensReply } from "../../../shared/ui";
import {
  buildDeclarativeMobileProduct,
  fetchDeclarativeScreens,
  mergeMobileProducts,
} from "../lib/declarativeUi";
import type { AppState, Store } from "../lib/store";
import type { Product } from "./contributions";
import { createMobileDeclarativeScreenComponent } from "./DeclarativeScreen";

const PRODUCT_TOPIC = "helyx.product";

export { buildDeclarativeMobileProduct, fetchDeclarativeScreens, mergeMobileProducts };

export function useDeclarativeUi(store: Store, state: AppState, enabled: boolean): Product | null {
  const [reply, setReply] = useState<UiScreensReply | null>(null);
  const connected = enabled && state.phase === "ready" && state.snapshot.connected;
  const epoch = state.snapshot.epoch;
  const serverGen = state.serverGen;

  useEffect(() => {
    if (!connected) {
      setReply(null);
      return;
    }

    let cancelled = false;
    let seq = 0;

    const loadScreens = async () => {
      const mySeq = ++seq;
      const result = await fetchDeclarativeScreens(store);
      if (cancelled || mySeq !== seq || result === "transient_error") return;
      setReply(result);
    };

    const unsub = store.subscribeChanges([PRODUCT_TOPIC], () => {
      void loadScreens();
    });
    void loadScreens();

    return () => {
      cancelled = true;
      unsub();
    };
  }, [store, connected, epoch, serverGen]);

  return useMemo(
    () => (reply ? buildDeclarativeMobileProduct(reply, createMobileDeclarativeScreenComponent) : null),
    [reply],
  );
}
