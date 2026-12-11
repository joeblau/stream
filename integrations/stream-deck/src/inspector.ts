import streamDeck from "@elgato/streamdeck";
import type { JsonValue } from "@elgato/utils";
// The SDK addresses the property inspector only after Stream Deck reports it
// appearing, so an inspector that was already open when the plugin started or
// was reinstalled never hears back and sits at "Connecting…". Any message from
// an inspector proves it is open, so remember that action and address it
// directly over the SDK's own Stream Deck connection (not exported by the
// package; pinned SDK 3.0.1).
import { connection } from "../node_modules/@elgato/streamdeck/dist/plugin/connection.js";

type InspectorAction = { readonly id: string; readonly manifestId: string; getSettings(): Promise<JsonValue> };
let announced: InspectorAction | undefined;
let lastDelivered = new Map<string, string>();

/** Call from every `sendToPlugin` handler: that inspector is open now. */
export function noteInspector(action: InspectorAction): void {
  announced = action;
}
/** The action whose property inspector is open, if any. */
export function currentInspector(): InspectorAction | undefined {
  // Prefer the most recently messaging inspector when Stream Deck missed a
  // prior disappear event or hasn't updated `streamDeck.ui.action` yet.
  return announced ?? streamDeck.ui.action;
}
export async function sendToInspector(payload: JsonValue, target?: InspectorAction, force = false): Promise<void> {
  const action = target ?? currentInspector();
  if (!action) return;
  const serialized = JSON.stringify(payload);
  if (!force && lastDelivered.get(action.id) === serialized) return;
  lastDelivered.set(action.id, serialized);
  await connection.send({ event: "sendToPropertyInspector", context: action.id, payload });
}
export function resetInspectorCache(actionID?: string): void {
  if (actionID) lastDelivered.delete(actionID);
  else lastDelivered.clear();
}
// Stream Deck's own appear/disappear events keep active routing accurate.
streamDeck.ui.onDidAppear(ev => { announced = ev.action as unknown as InspectorAction; lastDelivered.delete(ev.action.id); });
streamDeck.ui.onDidDisappear(ev => {
  lastDelivered.delete(ev.action.id);
  if (announced?.id === ev.action.id) announced = undefined;
});
