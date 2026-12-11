import type { NativeStackScreenProps } from "@react-navigation/native-stack";

/** The stack: the thread list, and one thread on top of it, by its id. */
export type RootStack = {
  Threads: undefined;
  Thread: { id: string };
};

export type ScreenProps<K extends keyof RootStack> = NativeStackScreenProps<RootStack, K>;
