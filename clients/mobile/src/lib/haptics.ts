// The haptics of the gesture table (`helyx-ios-design.md`, section 4).

import * as Haptics from "expo-haptics";

const safe = (p: Promise<void>) => void p.catch(() => {});

export const haptic = {
  /** A swipe threshold, Send. */
  light: () => safe(Haptics.impactAsync(Haptics.ImpactFeedbackStyle.Light)),
  /** Deny, Stop. */
  rigid: () => safe(Haptics.impactAsync(Haptics.ImpactFeedbackStyle.Rigid)),
  /** Approve, Submit, Answer, and the result of Commit, Push, and Restore. */
  success: () => safe(Haptics.notificationAsync(Haptics.NotificationFeedbackType.Success)),
};
