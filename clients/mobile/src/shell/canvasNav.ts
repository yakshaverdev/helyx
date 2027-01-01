// Pure navigation state machine for Mobile's CanvasRoot (per-tab screen stacks,
// sheets, and chat modal).

import {
  canGoBackScreen,
  currentScreenRoute,
  initialScreenNav,
  openScreenRoute,
  popScreenRoute,
  reconcileScreenNav,
  selectScreenTab,
  type ScreenNavState,
  type ScreenParams,
  type ScreenRoute,
} from "../../../shared/screenNav";

export interface CanvasNavState {
  activeScreenId: string | null;
  screenNav: ScreenNavState;
  settingsOpen: boolean;
  moreOpen: boolean;
  chatOpen: boolean;
  chatThreadId: string | null;
}

export type CanvasNavAction =
  | {
      type: "open_screen";
      id: string;
      params?: ScreenParams;
      screenIds: readonly string[];
      allScreenIds?: readonly string[];
    }
  | { type: "select_tab"; id: string; screenIds: readonly string[] }
  | { type: "pop_screen" }
  | { type: "reconcile_screens"; screenIds: readonly string[]; allScreenIds?: readonly string[] }
  | { type: "open_chat"; enabled: boolean; newThread?: boolean }
  | { type: "select_thread"; id: string }
  | { type: "handoff_received"; enabled: boolean }
  | { type: "chat_back" }
  | { type: "close_chat" }
  | { type: "set_settings"; open: boolean }
  | { type: "set_more"; open: boolean };

export function initialCanvasNav(firstScreenId: string | null): CanvasNavState {
  const screenNav = initialScreenNav(firstScreenId);
  return {
    activeScreenId: currentScreenRoute(screenNav)?.screen ?? firstScreenId,
    screenNav,
    settingsOpen: false,
    moreOpen: false,
    chatOpen: false,
    chatThreadId: null,
  };
}

export function currentCanvasRoute(state: CanvasNavState): ScreenRoute | null {
  return currentScreenRoute(state.screenNav);
}

export function canGoBackCanvas(state: CanvasNavState): boolean {
  return canGoBackScreen(state.screenNav);
}

export function canvasNavReducer(state: CanvasNavState, action: CanvasNavAction): CanvasNavState {
  switch (action.type) {
    case "open_screen": {
      const allowed = action.allScreenIds ?? action.screenIds;
      if (!allowed.includes(action.id)) return state;
      const nextNav = openScreenRoute(
        reconcileScreenNav(state.screenNav, action.screenIds, allowed),
        action.id,
        action.screenIds,
        action.params,
        allowed,
      );
      return {
        ...state,
        activeScreenId: currentScreenRoute(nextNav)?.screen ?? null,
        screenNav: nextNav,
        settingsOpen: false,
        moreOpen: false,
        chatOpen: false,
      };
    }
    case "select_tab": {
      if (!action.screenIds.includes(action.id)) return state;
      const nextNav = selectScreenTab(state.screenNav, action.id, action.screenIds);
      return {
        ...state,
        activeScreenId: currentScreenRoute(nextNav)?.screen ?? null,
        screenNav: nextNav,
        settingsOpen: false,
        moreOpen: false,
        chatOpen: false,
      };
    }
    case "pop_screen": {
      const nextNav = popScreenRoute(state.screenNav);
      if (nextNav === state.screenNav) return state;
      return {
        ...state,
        activeScreenId: currentScreenRoute(nextNav)?.screen ?? null,
        screenNav: nextNav,
      };
    }
    case "reconcile_screens": {
      const nextNav = reconcileScreenNav(state.screenNav, action.screenIds, action.allScreenIds);
      if (nextNav === state.screenNav) return state;
      return {
        ...state,
        activeScreenId: currentScreenRoute(nextNav)?.screen ?? null,
        screenNav: nextNav,
      };
    }
    case "open_chat":
      if (!action.enabled) return state;
      return {
        ...state,
        settingsOpen: false,
        moreOpen: false,
        chatOpen: true,
        chatThreadId: action.newThread ? null : state.chatThreadId,
      };
    case "select_thread":
      return { ...state, chatOpen: true, chatThreadId: action.id };
    case "handoff_received":
      if (!action.enabled) return state;
      return { ...state, settingsOpen: false, moreOpen: false, chatOpen: true, chatThreadId: null };
    case "chat_back":
      if (state.chatThreadId !== null) return { ...state, chatThreadId: null };
      return { ...state, chatOpen: false };
    case "close_chat":
      return { ...state, chatOpen: false };
    case "set_settings":
      return { ...state, settingsOpen: action.open };
    case "set_more":
      return { ...state, moreOpen: action.open };
  }
}
