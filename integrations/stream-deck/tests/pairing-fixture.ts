/** Plays Stream's side of automatic Stream Deck pairing for the plugin fixtures:
 * acknowledge `pair`, route a one-time code through the simulated Stream Deck
 * socket as a deep link, then trade that code for the fixture credentials. */
export const PAIRING_CODE = "b".repeat(64);
export type FixturePairing = { clientID: string; token: string };
export function answerPairing(request: { type: string; code?: string }, send: (type: string, payload?: object) => void,
  deepLink: (url: string) => void, pairing: FixturePairing): boolean {
  if (request.type !== "pair") return false;
  if (request.code === undefined) { send("pairing"); deepLink(`/pair?code=${PAIRING_CODE}`); }
  else if (request.code === PAIRING_CODE) send("paired", { credentials: { clientID: pairing.clientID, token: pairing.token } });
  else send("error", { error: { code: "unauthorized", message: "The Stream Deck pairing code expired." } });
  return true;
}
export const deepLinkFrame = (url: string) => JSON.stringify({ event: "didReceiveDeepLink", payload: { url } });
