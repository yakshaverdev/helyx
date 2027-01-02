export {
  createWebSurfaceHostController,
  isAllowedSurfaceOp,
  parseWebSurfaceReply,
  SURFACE_MAX_IN_FLIGHT,
} from "./bridge";
export {
  buildWebSurfaceDocument,
  escapeInlineTag,
  generateSurfaceToken,
  WEB_SURFACE_CSP,
} from "./document";
export type {
  WebSurfaceClientMessage,
  WebSurfaceHostController,
  WebSurfaceHostMessage,
  WebSurfaceHostOptions,
  WebSurfaceReply,
  WebSurfaceSafeArea,
  WebSurfaceTheme,
  WebSurfaceTransport,
} from "./types";
