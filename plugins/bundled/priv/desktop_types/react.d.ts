// Minimal React 19 + DOM JSX declarations shipped for zero-Node Helyx products.
// If a product installs `@types/react` (in the project root or `clients/desktop/`),
// `tsconfig.json` resolves that package first.

export type Key = string | number | bigint;
export type ReactNode =
  | ReactElement
  | string
  | number
  | bigint
  | boolean
  | null
  | undefined
  | Iterable<ReactNode>;

export interface ReactElement<P = any, T extends string | JSXElementConstructor<any> = string | JSXElementConstructor<any>> {
  type: T;
  props: P;
  key: string | null;
}

export interface ReactPortal extends ReactElement {
  children: ReactNode;
}

export type JSXElementConstructor<P> =
  | ((props: P) => ReactNode)
  | (new (props: P) => Component<P, any>);

export type ComponentProps<T extends keyof JSX.IntrinsicElements | JSXElementConstructor<any>> =
  T extends JSXElementConstructor<infer P>
    ? P
    : T extends keyof JSX.IntrinsicElements
      ? JSX.IntrinsicElements[T]
      : {};
export type PropsWithoutRef<P> = P extends any ? ("ref" extends keyof P ? Omit<P, "ref"> : P) : P;
export type ComponentPropsWithoutRef<T extends keyof JSX.IntrinsicElements | JSXElementConstructor<any>> =
  PropsWithoutRef<ComponentProps<T>>;
export type PropsWithChildren<P = unknown> = P & { children?: ReactNode };
export type FC<P = {}> = (props: P) => ReactNode;
export type FunctionComponent<P = {}> = FC<P>;
export type ComponentType<P = {}> = ComponentClass<P> | FunctionComponent<P>;

export interface ComponentClass<P = {}, S = any> {
  new (props: P, context?: any): Component<P, S>;
}

export declare class Component<P = {}, S = {}> {
  readonly props: Readonly<P>;
  state: Readonly<S>;
  constructor(props: P);
  setState(state: Partial<S> | ((prevState: Readonly<S>, props: Readonly<P>) => Partial<S> | null)): void;
  render(): ReactNode;
}

export interface RefObject<T> {
  current: T;
}

export type RefCallback<T> = (instance: T | null) => void | (() => void);
export type Ref<T> = RefCallback<T> | RefObject<T | null> | null;

export interface RefAttributes<T> {
  key?: Key | null;
  ref?: Ref<T>;
}

export interface ForwardRefExoticComponent<P> {
  (props: P): ReactNode;
}

export interface Context<T> {
  (props: { value: T; children?: ReactNode }): ReactNode;
  Provider: ComponentType<{ value: T; children?: ReactNode }>;
  Consumer: ComponentType<{ children: (value: T) => ReactNode }>;
  displayName?: string;
}

export type Dispatch<A> = (value: A) => void;
export type SetStateAction<S> = S | ((prevState: S) => S);
export type DependencyList = readonly unknown[];
export type EffectCallback = () => void | (() => void);
export type TransitionStartFunction = (callback: () => void | Promise<void>) => void;
export type Usable<T> = PromiseLike<T> | Context<T>;

export interface CSSProperties {
  [key: string]: string | number | undefined;
}

export interface SyntheticEvent<T = Element, E = Event> {
  nativeEvent: E;
  currentTarget: EventTarget & T;
  target: EventTarget;
  bubbles: boolean;
  cancelable: boolean;
  defaultPrevented: boolean;
  type: string;
  preventDefault(): void;
  stopPropagation(): void;
}

export interface ChangeEvent<T = Element> extends SyntheticEvent<T> {
  target: EventTarget & T;
}
export interface FormEvent<T = Element> extends SyntheticEvent<T> {}
export interface FocusEvent<T = Element> extends SyntheticEvent<T, globalThis.FocusEvent> {}
export interface MouseEvent<T = Element> extends SyntheticEvent<T, globalThis.MouseEvent> {
  altKey: boolean;
  button: number;
  clientX: number;
  clientY: number;
  ctrlKey: boolean;
  metaKey: boolean;
  shiftKey: boolean;
}
export interface KeyboardEvent<T = Element> extends SyntheticEvent<T, globalThis.KeyboardEvent> {
  altKey: boolean;
  code: string;
  ctrlKey: boolean;
  key: string;
  metaKey: boolean;
  repeat: boolean;
  shiftKey: boolean;
}
export interface ClipboardEvent<T = Element> extends SyntheticEvent<T, globalThis.ClipboardEvent> {
  clipboardData: DataTransfer;
}
export interface DragEvent<T = Element> extends MouseEvent<T> {
  dataTransfer: DataTransfer;
}
export interface PointerEvent<T = Element> extends MouseEvent<T> {
  pointerId: number;
}
export interface WheelEvent<T = Element> extends MouseEvent<T> {
  deltaMode: number;
  deltaX: number;
  deltaY: number;
  deltaZ: number;
}

export interface DOMAttributes<T> {
  children?: ReactNode;
  dangerouslySetInnerHTML?: { __html: string };
  onAnimationEnd?: (e: SyntheticEvent<T>) => void;
  onBlur?: (e: FocusEvent<T>) => void;
  onChange?: (e: ChangeEvent<T>) => void;
  onClick?: (e: MouseEvent<T>) => void;
  onContextMenu?: (e: MouseEvent<T>) => void;
  onCopy?: (e: ClipboardEvent<T>) => void;
  onDoubleClick?: (e: MouseEvent<T>) => void;
  onDragEnd?: (e: DragEvent<T>) => void;
  onDragEnter?: (e: DragEvent<T>) => void;
  onDragLeave?: (e: DragEvent<T>) => void;
  onDragOver?: (e: DragEvent<T>) => void;
  onDragStart?: (e: DragEvent<T>) => void;
  onDrop?: (e: DragEvent<T>) => void;
  onFocus?: (e: FocusEvent<T>) => void;
  onInput?: (e: FormEvent<T>) => void;
  onKeyDown?: (e: KeyboardEvent<T>) => void;
  onKeyUp?: (e: KeyboardEvent<T>) => void;
  onMouseDown?: (e: MouseEvent<T>) => void;
  onMouseEnter?: (e: MouseEvent<T>) => void;
  onMouseLeave?: (e: MouseEvent<T>) => void;
  onMouseMove?: (e: MouseEvent<T>) => void;
  onMouseUp?: (e: MouseEvent<T>) => void;
  onPaste?: (e: ClipboardEvent<T>) => void;
  onPointerDown?: (e: PointerEvent<T>) => void;
  onPointerMove?: (e: PointerEvent<T>) => void;
  onPointerUp?: (e: PointerEvent<T>) => void;
  onScroll?: (e: SyntheticEvent<T>) => void;
  onSubmit?: (e: FormEvent<T>) => void;
  onTransitionEnd?: (e: SyntheticEvent<T>) => void;
  onWheel?: (e: WheelEvent<T>) => void;
}

export interface AriaAttributes {
  role?: string;
  "aria-label"?: string;
  "aria-labelledby"?: string;
  "aria-describedby"?: string;
  "aria-hidden"?: boolean | "true" | "false";
  "aria-expanded"?: boolean | "true" | "false";
  "aria-pressed"?: boolean | "mixed" | "true" | "false";
  "aria-selected"?: boolean | "true" | "false";
  "aria-checked"?: boolean | "mixed" | "true" | "false";
  "aria-current"?: boolean | "page" | "step" | "location" | "date" | "time" | "true" | "false";
  "aria-disabled"?: boolean | "true" | "false";
  "aria-live"?: "off" | "assertive" | "polite";
  "aria-haspopup"?: boolean | "menu" | "listbox" | "tree" | "grid" | "dialog" | "true" | "false";
}

export interface HTMLAttributes<T> extends DOMAttributes<T>, AriaAttributes {
  key?: Key | null;
  ref?: Ref<T>;
  id?: string;
  className?: string;
  style?: CSSProperties;
  title?: string;
  tabIndex?: number;
  hidden?: boolean;
  draggable?: boolean;
  contentEditable?: boolean | "inherit" | "plaintext-only";
  inputMode?: "none" | "text" | "tel" | "url" | "email" | "numeric" | "decimal" | "search";
  spellCheck?: boolean;
  dir?: string;
  lang?: string;
  [dataAttr: `data-${string}`]: string | number | boolean | undefined;
}

export interface ButtonHTMLAttributes<T> extends HTMLAttributes<T> {
  autoFocus?: boolean;
  disabled?: boolean;
  form?: string;
  name?: string;
  type?: "submit" | "reset" | "button";
  value?: string | readonly string[] | number;
}

export interface InputHTMLAttributes<T> extends HTMLAttributes<T> {
  accept?: string;
  autoComplete?: string;
  autoFocus?: boolean;
  checked?: boolean;
  defaultChecked?: boolean;
  defaultValue?: string | number | readonly string[];
  disabled?: boolean;
  list?: string;
  max?: number | string;
  maxLength?: number;
  min?: number | string;
  minLength?: number;
  multiple?: boolean;
  name?: string;
  pattern?: string;
  placeholder?: string;
  readOnly?: boolean;
  required?: boolean;
  step?: number | string;
  type?: string;
  value?: string | readonly string[] | number;
}

export interface TextareaHTMLAttributes<T> extends HTMLAttributes<T> {
  autoComplete?: string;
  autoFocus?: boolean;
  cols?: number;
  defaultValue?: string | number | readonly string[];
  disabled?: boolean;
  maxLength?: number;
  minLength?: number;
  name?: string;
  placeholder?: string;
  readOnly?: boolean;
  required?: boolean;
  rows?: number;
  value?: string | readonly string[] | number;
}

export interface SelectHTMLAttributes<T> extends HTMLAttributes<T> {
  autoFocus?: boolean;
  defaultValue?: string | number | readonly string[];
  disabled?: boolean;
  multiple?: boolean;
  name?: string;
  required?: boolean;
  size?: number;
  value?: string | readonly string[] | number;
}

export interface OptionHTMLAttributes<T> extends HTMLAttributes<T> {
  disabled?: boolean;
  label?: string;
  selected?: boolean;
  value?: string | readonly string[] | number;
}

export interface AnchorHTMLAttributes<T> extends HTMLAttributes<T> {
  download?: string | boolean;
  href?: string;
  rel?: string;
  target?: string;
}

export interface FormHTMLAttributes<T> extends HTMLAttributes<T> {
  action?: string;
  method?: string;
  noValidate?: boolean;
}

export interface LabelHTMLAttributes<T> extends HTMLAttributes<T> {
  htmlFor?: string;
}

export interface ImgHTMLAttributes<T> extends HTMLAttributes<T> {
  alt?: string;
  decoding?: "async" | "auto" | "sync";
  height?: number | string;
  loading?: "eager" | "lazy";
  src?: string;
  width?: number | string;
}

export interface MediaHTMLAttributes<T> extends HTMLAttributes<T> {
  autoPlay?: boolean;
  controls?: boolean;
  loop?: boolean;
  muted?: boolean;
  preload?: string;
  src?: string;
}

export interface VideoHTMLAttributes<T> extends MediaHTMLAttributes<T> {
  height?: number | string;
  playsInline?: boolean;
  poster?: string;
  width?: number | string;
}

export interface IframeHTMLAttributes<T> extends HTMLAttributes<T> {
  allow?: string;
  height?: number | string;
  name?: string;
  sandbox?: string;
  src?: string;
  srcDoc?: string;
  width?: number | string;
}

export interface DialogHTMLAttributes<T> extends HTMLAttributes<T> {
  open?: boolean;
}

export interface ProgressHTMLAttributes<T> extends HTMLAttributes<T> {
  max?: number | string;
  value?: string | readonly string[] | number;
}

export interface SVGAttributes<T> extends DOMAttributes<T>, AriaAttributes {
  key?: Key | null;
  ref?: Ref<T>;
  id?: string;
  className?: string;
  style?: CSSProperties;
  width?: number | string;
  height?: number | string;
  viewBox?: string;
  fill?: string;
  stroke?: string;
  strokeWidth?: number | string;
  strokeDasharray?: string | number;
  strokeLinecap?: "inherit" | "butt" | "round" | "square";
  strokeLinejoin?: "inherit" | "miter" | "round" | "bevel";
  opacity?: number | string;
  offset?: number | string;
  stopColor?: string;
  stopOpacity?: number | string;
  d?: string;
  cx?: number | string;
  cy?: number | string;
  r?: number | string;
  x?: number | string;
  y?: number | string;
  x1?: number | string;
  y1?: number | string;
  x2?: number | string;
  y2?: number | string;
  rx?: number | string;
  ry?: number | string;
  points?: string;
  textAnchor?: string;
  fontSize?: number | string;
}

export declare const Fragment: ComponentType<{ children?: ReactNode; key?: Key | null }>;
export declare const Suspense: ComponentType<{ fallback?: ReactNode; children?: ReactNode }>;

export declare function createElement<P extends object>(
  type: ComponentType<P> | string,
  props?: P | null,
  ...children: ReactNode[]
): ReactElement<P>;
export declare function useState<S>(initialState: S | (() => S)): [S, Dispatch<SetStateAction<S>>];
export declare function useState<S = undefined>(): [S | undefined, Dispatch<SetStateAction<S | undefined>>];
export declare function useEffect(effect: EffectCallback, deps?: DependencyList): void;
export declare function useLayoutEffect(effect: EffectCallback, deps?: DependencyList): void;
export declare function useRef<T>(initialValue: T): RefObject<T>;
export declare function useRef<T>(initialValue: T | null): RefObject<T | null>;
export declare function useRef<T = undefined>(initialValue?: undefined): RefObject<T | undefined>;
export declare function useMemo<T>(factory: () => T, deps: DependencyList): T;
export declare function useCallback<T extends (...args: any[]) => any>(callback: T, deps: DependencyList): T;
export declare function useReducer<S, A>(reducer: (state: S, action: A) => S, initialState: S): [S, Dispatch<A>];
export declare function useReducer<S, I, A>(reducer: (state: S, action: A) => S, initialArg: I, init: (arg: I) => S): [S, Dispatch<A>];
export declare function useId(): string;
export declare function useDeferredValue<T>(value: T, initialValue?: T): T;
export declare function useTransition(): [boolean, TransitionStartFunction];
export declare function useSyncExternalStore<Snapshot>(
  subscribe: (onStoreChange: () => void) => () => void,
  getSnapshot: () => Snapshot,
  getServerSnapshot?: () => Snapshot,
): Snapshot;
export declare function useImperativeHandle<T, R extends T>(ref: Ref<T> | undefined, init: () => R, deps?: DependencyList): void;
export declare function use<T>(usable: Usable<T>): T;
export declare function createContext<T>(defaultValue: T): Context<T>;
export declare function useContext<T>(context: Context<T>): T;
export declare function memo<P extends object>(component: ComponentType<P>): ComponentType<P>;
export declare function lazy<T extends ComponentType<any>>(factory: () => Promise<{ default: T }>): T;
export declare function forwardRef<T, P = {}>(
  render: (props: P, ref: Ref<T>) => ReactNode,
): ForwardRefExoticComponent<P & { ref?: Ref<T> }>;

export declare namespace JSX {
  type ElementType<P = any> = keyof IntrinsicElements | JSXElementConstructor<P>;
  type Element = ReactElement<any, any>;
  interface ElementChildrenAttribute {
    children: {};
  }
  interface IntrinsicAttributes {
    key?: Key | null;
  }
  interface IntrinsicElements {
    a: AnchorHTMLAttributes<HTMLAnchorElement>;
    article: HTMLAttributes<HTMLElement>;
    aside: HTMLAttributes<HTMLElement>;
    audio: MediaHTMLAttributes<HTMLAudioElement>;
    b: HTMLAttributes<HTMLElement>;
    blockquote: HTMLAttributes<HTMLQuoteElement>;
    br: HTMLAttributes<HTMLBRElement>;
    button: ButtonHTMLAttributes<HTMLButtonElement>;
    canvas: HTMLAttributes<HTMLCanvasElement> & { width?: number | string; height?: number | string };
    circle: SVGAttributes<SVGCircleElement>;
    code: HTMLAttributes<HTMLElement>;
    dd: HTMLAttributes<HTMLElement>;
    defs: SVGAttributes<SVGDefsElement>;
    details: HTMLAttributes<HTMLDetailsElement> & { open?: boolean };
    dialog: DialogHTMLAttributes<HTMLDialogElement>;
    div: HTMLAttributes<HTMLDivElement>;
    dl: HTMLAttributes<HTMLDListElement>;
    dt: HTMLAttributes<HTMLElement>;
    em: HTMLAttributes<HTMLElement>;
    fieldset: HTMLAttributes<HTMLFieldSetElement> & { disabled?: boolean };
    figure: HTMLAttributes<HTMLElement>;
    figcaption: HTMLAttributes<HTMLElement>;
    footer: HTMLAttributes<HTMLElement>;
    form: FormHTMLAttributes<HTMLFormElement>;
    g: SVGAttributes<SVGGElement>;
    h1: HTMLAttributes<HTMLHeadingElement>;
    h2: HTMLAttributes<HTMLHeadingElement>;
    h3: HTMLAttributes<HTMLHeadingElement>;
    h4: HTMLAttributes<HTMLHeadingElement>;
    h5: HTMLAttributes<HTMLHeadingElement>;
    h6: HTMLAttributes<HTMLHeadingElement>;
    header: HTMLAttributes<HTMLElement>;
    hr: HTMLAttributes<HTMLHRElement>;
    i: HTMLAttributes<HTMLElement>;
    iframe: IframeHTMLAttributes<HTMLIFrameElement>;
    img: ImgHTMLAttributes<HTMLImageElement>;
    input: InputHTMLAttributes<HTMLInputElement>;
    kbd: HTMLAttributes<HTMLElement>;
    label: LabelHTMLAttributes<HTMLLabelElement>;
    legend: HTMLAttributes<HTMLLegendElement>;
    li: HTMLAttributes<HTMLLIElement>;
    line: SVGAttributes<SVGLineElement>;
    linearGradient: SVGAttributes<SVGLinearGradientElement>;
    main: HTMLAttributes<HTMLElement>;
    mark: HTMLAttributes<HTMLElement>;
    nav: HTMLAttributes<HTMLElement>;
    ol: HTMLAttributes<HTMLOListElement>;
    optgroup: HTMLAttributes<HTMLOptGroupElement> & { disabled?: boolean; label?: string };
    option: OptionHTMLAttributes<HTMLOptionElement>;
    p: HTMLAttributes<HTMLParagraphElement>;
    path: SVGAttributes<SVGPathElement>;
    polygon: SVGAttributes<SVGPolygonElement>;
    polyline: SVGAttributes<SVGPolylineElement>;
    pre: HTMLAttributes<HTMLPreElement>;
    progress: ProgressHTMLAttributes<HTMLProgressElement>;
    rect: SVGAttributes<SVGRectElement>;
    s: HTMLAttributes<HTMLElement>;
    section: HTMLAttributes<HTMLElement>;
    select: SelectHTMLAttributes<HTMLSelectElement>;
    small: HTMLAttributes<HTMLElement>;
    span: HTMLAttributes<HTMLSpanElement>;
    stop: SVGAttributes<SVGStopElement>;
    strong: HTMLAttributes<HTMLElement>;
    summary: HTMLAttributes<HTMLElement>;
    svg: SVGAttributes<SVGSVGElement>;
    table: HTMLAttributes<HTMLTableElement>;
    tbody: HTMLAttributes<HTMLTableSectionElement>;
    td: HTMLAttributes<HTMLTableCellElement> & { colSpan?: number; rowSpan?: number };
    text: SVGAttributes<SVGTextElement>;
    textarea: TextareaHTMLAttributes<HTMLTextAreaElement>;
    tfoot: HTMLAttributes<HTMLTableSectionElement>;
    th: HTMLAttributes<HTMLTableCellElement> & { colSpan?: number; rowSpan?: number; scope?: string };
    thead: HTMLAttributes<HTMLTableSectionElement>;
    time: HTMLAttributes<HTMLTimeElement> & { dateTime?: string };
    tr: HTMLAttributes<HTMLTableRowElement>;
    ul: HTMLAttributes<HTMLUListElement>;
    video: VideoHTMLAttributes<HTMLVideoElement>;
  }
}
