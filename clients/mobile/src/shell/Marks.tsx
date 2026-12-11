// The whose-move marks. Your move: a solid marigold dot with a 1 pt
// `you-line` edge. The agent's move: an ultramarine open ring that turns in
// 0.9 s, or a still dotted ring with Reduce Motion. Idle: an empty slot, with
// no mark and no color.

import { useEffect, useRef, useState } from "react";
import { AccessibilityInfo, Animated, Easing, View } from "react-native";
import Svg, { Circle } from "react-native-svg";
import { useTheme } from "../theme/ThemeProvider";
import { motion } from "../theme/tokens";
import type { Attention } from "../lib/attention";

/** True while the person asks for reduced motion. */
export function useReduceMotion(): boolean {
  const [reduce, setReduce] = useState(false);
  useEffect(() => {
    let live = true;
    AccessibilityInfo.isReduceMotionEnabled().then((v) => live && setReduce(v));
    const sub = AccessibilityInfo.addEventListener("reduceMotionChanged", setReduce);
    return () => {
      live = false;
      sub.remove();
    };
  }, []);
  return reduce;
}

export function YouDot({ size = 8 }: { size?: number }) {
  const { c } = useTheme();
  return <View style={{ width: size, height: size, borderRadius: size / 2, backgroundColor: c.you, borderWidth: 1, borderColor: c.youLine }} />;
}

export function AgentRing({ size = 10 }: { size?: number }) {
  const { c } = useTheme();
  const reduce = useReduceMotion();
  const spin = useRef(new Animated.Value(0)).current;
  useEffect(() => {
    if (reduce) return;
    const loop = Animated.loop(Animated.timing(spin, { toValue: 1, duration: motion.ring, easing: Easing.linear, useNativeDriver: true }));
    loop.start();
    return () => loop.stop();
  }, [reduce, spin]);
  const r = size / 2 - 1;
  const ring = (
    <Svg width={size} height={size} viewBox={`0 0 ${size} ${size}`}>
      <Circle
        cx={size / 2}
        cy={size / 2}
        r={r}
        stroke={c.agent}
        strokeWidth={1.75}
        fill="none"
        strokeLinecap="round"
        strokeDasharray={reduce ? "1.5 2" : `${Math.PI * r * 1.4} ${Math.PI * r * 0.6}`}
      />
    </Svg>
  );
  if (reduce) return ring;
  const rotate = spin.interpolate({ inputRange: [0, 1], outputRange: ["0deg", "360deg"] });
  return <Animated.View style={{ transform: [{ rotate }] }}>{ring}</Animated.View>;
}

/** The mark of an attention state in a fixed slot, so titles line up. */
export function AttentionMark({ attention, slot = 14 }: { attention: Attention; slot?: number }) {
  return (
    <View style={{ width: slot, height: slot, alignItems: "center", justifyContent: "center" }}>
      {attention === "needs" ? <YouDot /> : attention === "working" ? <AgentRing /> : null}
    </View>
  );
}

/** The stream caret: an ultramarine block that blinks, still with Reduce Motion. */
export function Caret() {
  const { c } = useTheme();
  const reduce = useReduceMotion();
  const blink = useRef(new Animated.Value(1)).current;
  useEffect(() => {
    if (reduce) return;
    const loop = Animated.loop(
      Animated.sequence([
        Animated.timing(blink, { toValue: 0, duration: 450, useNativeDriver: true }),
        Animated.timing(blink, { toValue: 1, duration: 450, useNativeDriver: true }),
      ]),
    );
    loop.start();
    return () => loop.stop();
  }, [reduce, blink]);
  return <Animated.View style={{ width: 8, height: 16, backgroundColor: c.agent, opacity: reduce ? 1 : blink, marginLeft: 2, borderRadius: 1 }} />;
}
