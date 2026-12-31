// Pure navigation state machine for Mobile's CanvasRoot (screens, sheets, and chat modal).

export interface CanvasNavState {
  activeScreenId: string | null;
  settingsOpen: boolean;
  moreOpen: boolean;
  chatOpen: boolean;
  chatThreadId: string | null;
}

export type CanvasNavAction =
  | { type: "open_screen"; id: string; screenIds: readonly string[] }
  | { type: "open_chat"; enabled: boolean; newThread?: boolean }
  | { type: "select_thread"; id: string }
  | { type: "handoff_received"; enabled: boolean }
  | { type: "chat_back" }
  | { type: "close_chat" }
  | { type: "set_settings"; open: boolean }
  | { type: "set_more"; open: boolean };

export function initialCanvasNav(firstScreenId: string | null): CanvasNavState {
  return {
    activeScreenId: firstScreenId,
    settingsOpen: false,
    moreOpen: false,
    chatOpen: false,
    chatThreadId: null,
  };
}

export function canvasNavReducer(state: CanvasNavState, action: CanvasNavAction): CanvasNavState {
  switch (action.type) {
    case "open_screen":
      if (!action.screenIds.includes(action.id)) return state;
      return {
        ...state,
        activeScreenId: action.id,
        settingsOpen: false,
        moreOpen: false,
        chatOpen: false,
      };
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
