import type { JSX as ReactJSX, Key, ReactElement } from "react";

export { Fragment } from "react";
export declare function jsx(type: any, props: any, key?: Key): ReactElement;
export declare function jsxs(type: any, props: any, key?: Key): ReactElement;

export namespace JSX {
  export type ElementType<P = any> = ReactJSX.ElementType<P>;
  export type Element = ReactJSX.Element;
  export interface ElementChildrenAttribute extends ReactJSX.ElementChildrenAttribute {}
  export interface IntrinsicAttributes extends ReactJSX.IntrinsicAttributes {}
  export interface IntrinsicElements extends ReactJSX.IntrinsicElements {}
}
