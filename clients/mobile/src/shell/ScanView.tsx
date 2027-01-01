// The camera as a full-screen cover: a viewfinder with four corner marks, one
// caption, and Cancel. The ground is black in the two themes.

import { useEffect, useRef } from "react";
import { Linking, Modal, Pressable, StyleSheet, Text, View } from "react-native";
import { useSafeAreaInsets } from "react-native-safe-area-context";
import { CameraView, isPairCode, useCameraAccess } from "../lib/camera";
import { type as typeRoles, TOUCH } from "../theme/tokens";

const WHITE = "#ffffff";
const SIDE = 248;

export function ScanView({
  visible,
  onClose,
  onScan,
  inline = false,
}: {
  visible: boolean;
  onClose: () => void;
  onScan: (data: string) => void;
  /** When true, renders as an absolute overlay inside an existing modal to avoid nested native Modals on iOS. */
  inline?: boolean;
}) {
  const insets = useSafeAreaInsets();
  const access = useCameraAccess();
  const done = useRef(false);

  useEffect(() => {
    if (!visible) return;
    done.current = false;
    if (access.granted === false && !access.blocked) void access.request();
    if (access.granted === null) void access.request();
  }, [visible, access]);

  const content = (
    <View style={{ flex: 1, backgroundColor: "#000000" }}>
      {access.granted ? (
        <CameraView
          style={StyleSheet.absoluteFill}
          facing="back"
          barcodeScannerSettings={{ barcodeTypes: ["qr"] }}
          onBarcodeScanned={({ data }) => {
            if (done.current || !isPairCode(data)) return;
            done.current = true;
            onScan(data);
          }}
        />
      ) : null}
      <View style={{ flex: 1, alignItems: "center", justifyContent: "center", paddingHorizontal: 32 }}>
        {access.granted === false ? (
          <>
            <Text style={[typeRoles.body, { color: WHITE, textAlign: "center" }]}>Helyx needs the camera to scan the code. Turn it on in Settings.</Text>
            <Pressable accessibilityRole="button" onPress={() => void Linking.openSettings()} style={{ marginTop: 16, minHeight: TOUCH, paddingHorizontal: 20, borderRadius: 10, backgroundColor: WHITE, justifyContent: "center" }}>
              <Text style={[typeRoles.ui, { color: "#191817" }]}>Open Settings</Text>
            </Pressable>
          </>
        ) : (
          <>
            <View style={{ width: SIDE, height: SIDE }}>
              {(["tl", "tr", "bl", "br"] as const).map((corner) => (
                <View
                  key={corner}
                  style={{
                    position: "absolute",
                    width: 28,
                    height: 28,
                    borderColor: WHITE,
                    top: corner[0] === "t" ? 0 : undefined,
                    bottom: corner[0] === "b" ? 0 : undefined,
                    left: corner[1] === "l" ? 0 : undefined,
                    right: corner[1] === "r" ? 0 : undefined,
                    borderTopWidth: corner[0] === "t" ? 3 : 0,
                    borderBottomWidth: corner[0] === "b" ? 3 : 0,
                    borderLeftWidth: corner[1] === "l" ? 3 : 0,
                    borderRightWidth: corner[1] === "r" ? 3 : 0,
                    borderRadius: 4,
                  }}
                />
              ))}
            </View>
            <Text style={[typeRoles.ui, { color: WHITE, marginTop: 24, textAlign: "center" }]}>Point the camera at the code that the server shows.</Text>
          </>
        )}
      </View>
      <Pressable accessibilityRole="button" onPress={onClose} style={{ alignSelf: "center", marginBottom: insets.bottom + 16, minHeight: TOUCH, paddingHorizontal: 24, justifyContent: "center" }}>
        <Text style={[typeRoles.ui, { color: WHITE }]}>Cancel</Text>
      </Pressable>
    </View>
  );

  if (inline) {
    if (!visible) return null;
    return <View style={[StyleSheet.absoluteFill, { zIndex: 10 }]}>{content}</View>;
  }

  return (
    <Modal visible={visible} animationType="slide" presentationStyle="fullScreen" onRequestClose={onClose}>
      {content}
    </Modal>
  );
}
