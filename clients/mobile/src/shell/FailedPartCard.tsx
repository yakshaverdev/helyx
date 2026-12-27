// Calm inline failure card and error boundary for mobile product screens and
// contributions so broken views never vanish silently (#1175).

import { Component, type ReactNode } from "react";
import { View } from "react-native";
import { useTheme } from "../theme/ThemeProvider";
import { radius } from "../theme/tokens";
import { Button, T } from "./ui";

export interface FailedPartCardProps {
  name?: string;
  onRetry?: () => void;
  onUndo?: () => void;
  onFix?: () => void;
}

export function FailedPartCard({ name, onRetry, onUndo, onFix }: FailedPartCardProps) {
  const { c } = useTheme();
  return (
    <View
      accessibilityRole="alert"
      style={{
        margin: 16,
        padding: 16,
        borderRadius: radius.card,
        backgroundColor: c.block,
        borderWidth: 1,
        borderColor: c.rule,
        gap: 8,
      }}
    >
      <T variant="label">{name ? `${name} stopped working.` : "This part stopped working."}</T>
      <T variant="meta" tone="ink2">
        Your data is safe.
      </T>
      <View style={{ flexDirection: "row", flexWrap: "wrap", gap: 8, marginTop: 4 }}>
        {onUndo ? <Button label="Undo last change" kind="ink" onPress={onUndo} /> : null}
        {onFix ? <Button label="Fix it" kind="quiet" onPress={onFix} /> : null}
        {onRetry ? <Button label="Try again" kind="quiet" onPress={onRetry} /> : null}
      </View>
    </View>
  );
}

export class ErrorGuard extends Component<
  {
    children: ReactNode;
    name?: string;
    onUndo?: () => void;
    onFix?: () => void;
    onError?: (error: unknown) => void;
  },
  { failed: boolean }
> {
  state = { failed: false };

  static getDerivedStateFromError() {
    return { failed: true };
  }

  componentDidCatch(error: unknown) {
    console.warn("A mobile contribution failed:", error);
    this.props.onError?.(error);
  }

  private retry = () => this.setState({ failed: false });

  render() {
    if (!this.state.failed) return this.props.children;
    return <FailedPartCard name={this.props.name} onRetry={this.retry} onUndo={this.props.onUndo} onFix={this.props.onFix} />;
  }
}
