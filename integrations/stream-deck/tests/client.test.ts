import test from "node:test";
import assert from "node:assert/strict";
import net from "node:net";
import { randomUUID } from "node:crypto";
import { once } from "node:events";
import { StudioClient, validatePairing, type Snapshot, type Capability } from "../src/studio-client.ts";
import { feedback, keyImage } from "../src/feedback.ts";
async function waitUntil(check: () => boolean): Promise<void> {
  for (let i = 0; i < 400; ++i) { if (check()) return; await new Promise(resolve => setTimeout(resolve, 10)); }
  assert.fail("Controller test timed out");
}
const snapshot = (): Snapshot => ({ projectID: "project-a", revision: 1, stream: "idle", recording: "idle", preview: "active",
  pendingStagedEdits: true, stagedSceneID: "scene-a", programSceneID: "scene-b", layerVisibility: {},
  macroProgress: { phase: "idle", stepIndex: 0, totalSteps: 0, message: "" } });

test("pairing validates loopback, version, credential shape and port without echoing secrets", () => {
  const pairing = { version: 1, clientID: randomUUID(), token: "a".repeat(64), host: "127.0.0.1", port: 12345 };
  assert.equal(validatePairing(pairing).clientID, pairing.clientID);
  for (const invalid of [{ ...pairing, host: "0.0.0.0" }, { ...pairing, version: 2 }, { ...pairing, port: 0 }, { ...pairing, token: "secret" }, { ...pairing, clientID: "not-a-uuid" }]) {
    assert.throws(() => validatePairing(invalid), /pairing credentials this plugin can.t use/);
  }
});
test("feedback uses authoritative preview/program, paused recording, and missing/project states", () => {
  const state = snapshot();
  const scene = randomUUID(); state.stagedSceneID = scene;
  const id = `scene.${scene}.select`;
  const commands = new Map<string, Capability>([[id, { id, title: "Intro", category: "Scenes", available: true }]]);
  const binding = { commandID: id, projectID: state.projectID };
  assert.equal(feedback(binding, "Connected", state, commands).badge, "PVW");
  state.programSceneID = scene;
  assert.equal(feedback(binding, "Connected", state, commands).badge, "PGM");
  assert.equal(feedback(binding, "Disconnected", state, commands).unavailable, true);
  assert.equal(feedback({ ...binding, projectID: "other" }, "Connected", state, commands).title, "Project\nChanged");
  commands.delete(id);
  assert.equal(feedback(binding, "Connected", state, commands).title, "Missing\nResource");
  state.recording = "paused"; commands.set("output.record.stop", { id: "output.record.stop", title: "Stop Recording", category: "Output", available: true });
  assert.equal(feedback({ commandID: "output.record.stop", projectID: state.projectID }, "Connected", state, commands).badge, "PAUSED");
  state.recording = "preparing"; state.recordingCountdown = 3;
  assert.equal(feedback({ commandID: "output.record.stop", projectID: state.projectID }, "Connected", state, commands).badge, "REC IN 3");
  state.recordingCountdown = 0;
  assert.equal(feedback({ commandID: "output.record.stop", projectID: state.projectID }, "Connected", state, commands).badge, "PREPARING");
  state.stream = "connecting"; commands.set("output.stream.stop", { id: "output.stream.stop", title: "Cancel", category: "Output", available: true });
  assert.equal(feedback({ commandID: "output.stream.stop", projectID: state.projectID }, "Connected", state, commands).badge, "CONNECTING");
  const runningMacro = randomUUID(), otherMacro = randomUUID();
  state.macroProgress = { phase: "running", macroID: runningMacro.toUpperCase(), stepIndex: 0, totalSteps: 2, message: "" };
  for (const macroID of [runningMacro, otherMacro]) commands.set(`macro.${macroID}.run`, { id: `macro.${macroID}.run`, title: "Show Macro", category: "Macros", available: false });
  assert.equal(feedback({ commandID: `macro.${runningMacro}.run`, projectID: state.projectID }, "Connected", state, commands).badge, "1/2");
  assert.equal(feedback({ commandID: `macro.${otherMacro}.run`, projectID: state.projectID }, "Connected", state, commands).badge, "WAIT", "Other macros must not claim the running macro's progress");
  const disabledTally = Buffer.from(keyImage({ title: "End Stream", badge: "PGM", color: "#983c4a", unavailable: true }).split(",")[1]!, "base64").toString("utf8");
  assert.match(disabledTally, />PGM</, "Unavailable actions retain authoritative tally");
  assert.match(disabledTally, />UNAVAILABLE</, "Unavailable actions visibly distinguish availability from tally");
  assert.ok(keyImage({ title: "Name", badge: "<unsafe>", color: "#000000", unavailable: false }).startsWith("data:image/svg+xml;base64,"));
});

test("guest feedback follows local routing receipts and stale guest removal", () => {
  const state = snapshot(), guestID = randomUUID();
  state.interview = { phase: "connected", locked: false, members: [{ id: guestID.toUpperCase(), name: "Guest", membership: "onair", media: "ready",
    programAllowed: false, monitorAllowed: false, screenApproved: false, screenSharing: false }] };
  const commands = new Map<string, Capability>();
  const value = (suffix: string) => {
    const id = `interview.guest.${guestID}.${suffix}`;
    commands.set(id, { id, title: "Guest", category: "Guests", available: true });
    return feedback({ commandID: id, projectID: state.projectID }, "Connected", state, commands);
  };
  assert.equal(value("onair").badge, "BACKSTAGE", "Roster onair must not invent local Program admission");
  state.interview.members[0].programAllowed = true;
  assert.equal(value("onair").badge, "PGM ALLOWED");
  assert.equal(value("monitor.on").badge, "MONITOR OFF");
  state.interview.members[0].monitorAllowed = true;
  assert.equal(value("monitor.on").badge, "MONITOR ON");
  assert.equal(value("screen.approve").badge, "NOT APPROVED");
  state.interview.members[0].screenApproved = true;
  assert.equal(value("screen.approve").badge, "APPROVED");
  state.interview.members[0].screenSharing = true;
  assert.equal(value("screen.approve").badge, "SHARING");
  state.interview.members = [];
  assert.equal(value("onair").unavailable, true, "A stale catalogue cannot present a removed guest as ready");
  const id = "interview.lock";
  commands.set(id, { id, title: "Lock Room", category: "Guests", available: true });
  state.interview.phase = "disconnected";
  assert.equal(feedback({ commandID: id, projectID: state.projectID }, "Connected", state, commands).badge, "DISCONNECTED");
});

test("media feedback keeps playback, mute, loop, native/AU bypass and PDF page states independent", () => {
  const state = snapshot(), id = randomUUID();
  const base = `sound.${id}`, effect = `${base}.effects.highPass.bypass`, au = `${base}.au.${randomUUID()}.bypass`, pdf = `pdf.${randomUUID()}`;
  state.playback = { [base]: "playing" }; state.mutes = { [`${base}.gain`]: true };
  state.loops = { [base]: true }; state.effectsBypassed = { [effect]: true, [au]: false };
  state.pdfPages = { [pdf]: { currentPage: 2, pageCount: 8 } };
  const commands = new Map<string, Capability>();
  const badge = (commandID: string) => {
    commands.set(commandID, { id: commandID, title: "Media", category: "Audio", available: true });
    return feedback({ commandID, projectID: state.projectID }, "Connected", state, commands).badge;
  };
  assert.equal(badge(`${base}.pause`), "PLAYING");
  assert.equal(badge(`${base}.mute.off`), "MUTED");
  assert.equal(badge(`${base}.loop.off`), "LOOP ON");
  assert.equal(badge(`${effect}.off`), "BYPASSED");
  assert.equal(badge(au), "ACTIVE");
  assert.equal(badge(`${pdf}.goto`), "3/8");
  state.playback[base] = "paused"; assert.equal(badge(`${base}.play`), "PAUSED");
  state.loops[base] = false; assert.equal(badge(`${base}.loop`), "LOOP OFF");
  state.effectsBypassed[au] = true; assert.equal(badge(`${au}.on`), "BYPASSED");
  state.pdfPages[pdf] = { currentPage: 0, pageCount: 0 }; assert.equal(badge(`${pdf}.next`), "LOADING");
  commands.delete(`${base}.play`);
  assert.equal(feedback({ commandID: `${base}.play`, projectID: state.projectID }, "Connected", state, commands).unavailable, true);
});

test("native client authenticates/discovers stable IDs, follows state, and never replays on reconnect", async () => {
  const state = snapshot();
  const id = `scene.${randomUUID()}.select`;
  const commands: Capability[] = [{ id, title: "Intro", category: "Scenes", available: true }];
  const peers = new Set<net.Socket>();
  const sessions = new Map<net.Socket, string>();
  let commandCount = 0, dropNextCommand = false, handshakeCount = 0;
  const server = net.createServer(socket => {
    peers.add(socket); socket.on("close", () => peers.delete(socket));
    let buffer = "", session = randomUUID(), authenticated = false;
    sessions.set(socket, session);
    socket.on("data", data => {
      buffer += data.toString(); let newline: number;
      while ((newline = buffer.indexOf("\n")) >= 0) {
        const request = JSON.parse(buffer.slice(0, newline)); buffer = buffer.slice(newline + 1);
        const send = (type: string, payload: object = {}) => socket.write(JSON.stringify({ version: 1, type, id: request.id.toUpperCase(), sessionID: session, ...payload }) + "\n");
        if (request.type === "authenticate") { ++handshakeCount; authenticated = true; send("authenticated", { snapshot: state }); continue; }
        assert.equal(authenticated, true); assert.equal(request.sessionID, session);
        assert.equal(request.token, undefined, "Tokens only belong in the handshake");
        if (request.type === "subscribe") send("snapshot", { snapshot: state });
        if (request.type === "capabilities") send("capabilities", { commands, totalCommands: commands.length });
        if (request.type === "command") {
          ++commandCount;
          if (dropNextCommand) { dropNextCommand = false; socket.destroy(); }
          else send("result", { result: { succeeded: true }, snapshot: state });
        }
      }
    });
  });
  server.listen(0, "127.0.0.1"); await once(server, "listening");
  const port = (server.address() as net.AddressInfo).port;
  const client = new StudioClient();
  try {
    client.configure({ version: 1, clientID: randomUUID(), token: "a".repeat(64), port });
    await waitUntil(() => client.status === "Connected");
    assert.equal(client.capabilities.get(id)?.title, "Intro");
    await client.execute(id, state.projectID); assert.equal(commandCount, 1);
    commands[0].title = "Renamed Intro";
    await client.refreshCatalog(); assert.equal(client.capabilities.get(id)?.title, "Renamed Intro");
    state.stream = "connecting";
    state.interview = { phase: "connected", locked: false, members: [{ id: randomUUID(), name: "Actual wire guest", membership: "onair", media: "ready",
      programAllowed: false, monitorAllowed: true, screenApproved: false, screenSharing: false }] };
    state.loops = { "sound.stable": true }; state.effectsBypassed = { "sound.stable.effects.highPass.bypass": true };
    state.pdfPages = { "pdf.stable": { currentPage: 1, pageCount: 3 } };
    ++state.revision;
    for (const peer of peers) peer.write(JSON.stringify({ version: 1, type: "event", sessionID: sessions.get(peer), snapshot: state }) + "\n");
    await waitUntil(() => client.snapshot?.stream === "connecting");
    assert.deepEqual(client.snapshot?.interview, state.interview, "Native routing metadata must survive actual TCP delivery");
    assert.deepEqual(client.snapshot?.loops, state.loops);
    assert.deepEqual(client.snapshot?.effectsBypassed, state.effectsBypassed);
    assert.deepEqual(client.snapshot?.pdfPages, state.pdfPages);
    assert.notEqual(client.snapshot?.stream, "live", "Accepted commands cannot invent acknowledged LIVE");
    dropNextCommand = true;
    await assert.rejects(client.execute(id, state.projectID), /disconnected|retried/i);
    await waitUntil(() => client.status === "Connected" && handshakeCount >= 2);
    assert.equal(commandCount, 2, "Reconnect never sends the dropped command again");
    state.projectID = "project-b"; ++state.revision;
    for (const peer of peers) peer.write(JSON.stringify({ version: 1, type: "event", sessionID: sessions.get(peer), snapshot: state }) + "\n");
    await waitUntil(() => client.snapshot?.projectID === "project-b");
    await assert.rejects(client.execute(id, "project-a"), /configured project/);
    assert.equal(commandCount, 2);
    commands.splice(0); await client.refreshCatalog();
    await assert.rejects(client.execute(id, state.projectID), /missing/);
    assert.equal(commandCount, 2);
  } finally { client.close(); for (const peer of peers) peer.destroy(); await new Promise<void>(resolve => server.close(() => resolve())); }
});
test("version mismatch stays incompatible and does not spin or fake availability", async () => {
  const peers = new Set<net.Socket>(); let connections = 0;
  const server = net.createServer(socket => {
    ++connections; peers.add(socket); socket.on("close", () => peers.delete(socket));
    socket.once("data", () => socket.end(JSON.stringify({ version: 2, type: "authenticated" }) + "\n"));
  });
  server.listen(0, "127.0.0.1"); await once(server, "listening");
  const client = new StudioClient();
  try {
    client.configure({ version: 1, clientID: randomUUID(), token: "a".repeat(64), port: (server.address() as net.AddressInfo).port });
    await waitUntil(() => client.status === "Incompatible");
    await new Promise(resolve => setTimeout(resolve, 1100));
    assert.equal(connections, 1); assert.equal(client.snapshot, undefined); assert.equal(client.capabilities.size, 0);
  } finally { client.close(); for (const peer of peers) peer.destroy(); await new Promise<void>(resolve => server.close(() => resolve())); }
});

test("malformed and unexpected native responses stop safely without throwing from socket callbacks", async () => {
  const member = { id: randomUUID(), name: "Guest", membership: "waiting", media: "unavailable", programAllowed: false, monitorAllowed: false, screenApproved: false, screenSharing: false };
  const malformedInterviews = [
    { phase: "connected", locked: false, members: {} },
    { phase: "connected", locked: false, members: [{ ...member, programAllowed: "true" }] },
    { phase: "connected", locked: false, members: [member, { ...member, id: member.id.toUpperCase() }] },
    { phase: "connected", locked: false, members: Array.from({ length: 12 }, () => ({ ...member, id: randomUUID() })) },
  ];
  for (const frame of [null, { version: 1, type: "capabilities", commands: {} }, { version: 1, type: "authenticated", snapshot: {} },
    { version: 1, type: "authenticated", snapshot: { ...snapshot(), recordingCountdown: -1 } },
    { version: 1, type: "authenticated", snapshot: { ...snapshot(), recordingCountdown: 1.5 } },
    { version: 1, type: "authenticated", snapshot: { ...snapshot(), loops: { sound: "true" } } },
    { version: 1, type: "authenticated", snapshot: { ...snapshot(), effectsBypassed: { effect: 1 } } },
    ...[{ currentPage: -1, pageCount: 3 }, { currentPage: 3, pageCount: 3 }, { currentPage: 1, pageCount: 0 }, { currentPage: 0.5, pageCount: 3 }]
      .map(page => ({ version: 1, type: "authenticated", snapshot: { ...snapshot(), pdfPages: { pdf: page } } })),
    ...malformedInterviews.map(interview => ({ version: 1, type: "authenticated", snapshot: { ...snapshot(), interview } }))]) {
    const peers = new Set<net.Socket>();
    const server = net.createServer(socket => {
      peers.add(socket); socket.on("close", () => peers.delete(socket));
      socket.once("data", () => socket.end(JSON.stringify(frame) + "\n"));
    });
    server.listen(0, "127.0.0.1"); await once(server, "listening");
    const client = new StudioClient();
    try {
      client.configure({ version: 1, clientID: randomUUID(), token: "a".repeat(64), port: (server.address() as net.AddressInfo).port });
      await waitUntil(() => client.status === "Incompatible");
      assert.equal(client.snapshot, undefined); assert.equal(client.capabilities.size, 0);
    } finally { client.close(); for (const peer of peers) peer.destroy(); await new Promise<void>(resolve => server.close(() => resolve())); }
  }
});

test("an unpaired client finds Stream, trades the deep-linked one-time code for a token, and re-pairs after the token is revoked", async () => {
  const issued = { clientID: randomUUID(), token: "d".repeat(64) };
  let client: StudioClient | undefined;
  const requests: { type: string; code?: string; clientID?: string; token?: string }[] = [];
  let pairings = 0;
  const server = net.createServer(socket => {
    const sessionID = randomUUID(); let buffer = "";
    socket.on("data", data => {
      buffer += data.toString(); let newline: number;
      while ((newline = buffer.indexOf("\n")) >= 0) {
        const request = JSON.parse(buffer.slice(0, newline)); buffer = buffer.slice(newline + 1); requests.push(request);
        const send = (type: string, payload: object = {}) => socket.write(JSON.stringify({ version: 1, type, id: request.id, ...(type === "pairing" || type === "paired" || (type === "error" && request.type !== "authenticate" && request.type !== "pair") ? {} : { sessionID }), ...payload }) + "\n");
        if (request.type === "pair" && !request.code) {
          ++pairings; send("pairing");
          // A forged code arrives first; only the code Stream delivered may pair.
          client!.receivePairingCode("not-a-code"); setTimeout(() => client!.receivePairingCode("e".repeat(64)), 20);
        } else if (request.type === "pair") {
          if (request.code === "e".repeat(64)) send("paired", { credentials: issued });
          else send("error", { error: { code: "unauthorized", message: "The Stream Deck pairing code expired." } });
        } else if (request.type === "authenticate") {
          if (request.clientID !== issued.clientID || request.token !== issued.token) { send("error", { error: { code: "unauthorized", message: "Pair this client." } }); socket.end(); }
          else send("authenticated", { sessionID, snapshot: snapshot() });
        } else if (request.type === "subscribe") send("snapshot", { sessionID, snapshot: snapshot() });
        else if (request.type === "capabilities") send("capabilities", { sessionID, commands: [], totalCommands: 0 });
      }
    });
  });
  server.listen(0, "127.0.0.1"); await once(server, "listening");
  client = new StudioClient((server.address() as net.AddressInfo).port);
  try {
    client.start();
    await waitUntil(() => client!.status === "Connected");
    assert.equal(pairings, 1);
    assert.deepEqual(requests.filter(request => request.type === "pair").map(request => request.code ?? "request"), ["request", "e".repeat(64)]);
    const auth = requests.find(request => request.type === "authenticate")!;
    assert.equal(auth.clientID, issued.clientID); assert.equal(auth.token, issued.token);
    // Revoking in Stream (or a reset Keychain) makes the next authentication
    // fail; the client drops the stale token and pairs again on its own.
    issued.clientID = randomUUID();
    (client as unknown as { socket?: net.Socket }).socket?.destroy();
    await waitUntil(() => pairings === 2 && client!.status === "Connected");
    assert.equal(requests.filter(request => request.type === "authenticate").at(-1)!.clientID, issued.clientID);
  } finally { client.close(); server.close(); }
});

test("an unpaired client shows Open Stream while Stream isn't listening", async () => {
  const probe = net.createServer(); probe.listen(0, "127.0.0.1"); await once(probe, "listening");
  const port = (probe.address() as net.AddressInfo).port; await new Promise<void>(resolve => probe.close(() => resolve()));
  const client = new StudioClient(port);
  try { client.start(); await waitUntil(() => client.status === "Open Stream"); }
  finally { client.close(); }
});
