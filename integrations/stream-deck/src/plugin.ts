import streamDeck, { action, SingletonAction, type WillAppearEvent, type WillDisappearEvent,
  type DidReceiveSettingsEvent, type KeyDownEvent, type KeyUpEvent, type SendToPluginEvent,
  type PropertyInspectorDidAppearEvent, type KeyAction, type DialAction, type DialRotateEvent,
  type DialDownEvent, type DialUpEvent, type TouchTapEvent } from "@elgato/streamdeck";
import type { JsonValue } from "@elgato/utils";
import { execFile } from "node:child_process";
import { StudioClient } from "./studio-client.js";
import { feedback, keyImage, actionImage } from "./feedback.js";
import { noteInspector, currentInspector, sendToInspector, resetInspectorCache } from "./inspector.js";

type Settings = { commandID?: string; projectID?: string; value?: number; page?: number; text?: string; step?: number; category?: string };
const client = new StudioClient();
streamDeck.logger.setLevel("warn"); // Deep links carry a one-time pairing code; trace is forbidden.
function openStream(): Promise<boolean> {
  return new Promise(resolve => execFile("/usr/bin/open", ["-b", "com.joeblau.StreamMac"], error => {
    if (!error) client.reconnectNow();
    resolve(!error);
  }));
}

class StudioCommandAction extends SingletonAction<Settings> {
  private bindings = new Map<string, { action: KeyAction<Settings>; settings: Settings }>();
  private held = new Set<string>();
  private lastRender = new Map<string, { title?: string; image?: string }>();
  private rendering = false;
  private renderQueued = false;
  override readonly manifestId: string;
  constructor(private readonly name: string, private readonly target?: string | RegExp) {
    super();
    this.manifestId = "com.joeblau.stream-studio." + name;
  }
  private accepts(id: string): boolean {
    return typeof this.target === "string" ? id === this.target : this.target?.test(id) ?? true;
  }
  refresh(includeInspector = true): void {
    void this.renderAll().catch(() => {});
    if (includeInspector) void this.inspector().catch(() => {});
  }
  override async onWillAppear(ev: WillAppearEvent<Settings>): Promise<void> {
    if (!ev.action.isKey()) return;
    this.bindings.set(ev.action.id, { action: ev.action, settings: ev.payload.settings });
    await this.renderAll();
  }
  override onWillDisappear(ev: WillDisappearEvent<Settings>): void {
    this.bindings.delete(ev.action.id); this.held.delete(ev.action.id); this.lastRender.delete(ev.action.id);
    resetInspectorCache(ev.action.id);
    if (this.isRunScene) this.refresh(false);
  }
  deviceDisconnected(deviceID: string): void {
    for (const [id, binding] of this.bindings) if (binding.action.device.id === deviceID) {
      this.bindings.delete(id); this.held.delete(id); this.lastRender.delete(id);
      resetInspectorCache(id);
      if (this.isRunScene) this.refresh(false);
    }
  }
  private get isRunScene() { return this.manifestId.endsWith(".run-scene"); }
  override async onDidReceiveSettings(ev: DidReceiveSettingsEvent<Settings>): Promise<void> {
    if (ev.action.isKey()) this.bindings.set(ev.action.id, { action: ev.action, settings: ev.payload.settings });
    await this.renderAll(); await this.inspector();
  }
  override async onKeyDown(ev: KeyDownEvent<Settings>): Promise<void> {
    if (this.held.has(ev.action.id)) return;
    this.held.add(ev.action.id);
    try {
      const cached = this.bindings.get(ev.action.id);
      // Stream Deck does not echo didReceiveSettings back to the plugin after
      // plugin-initiated setSettings; keep the cached binding authoritative
      // when populated, and fall back to ev.payload.settings when empty.
      let settings: Settings = cached?.settings.commandID ? cached.settings
        : ev.payload.settings?.commandID ? ev.payload.settings
        : (cached?.settings ?? ev.payload.settings ?? {});
      if (typeof this.target === "string" && client.status === "Connected" && client.snapshot
          && client.capabilities.has(this.target)
          && (settings.commandID !== this.target || settings.projectID !== client.snapshot.projectID)) {
        settings = { commandID: this.target, projectID: client.snapshot.projectID };
        if (cached) cached.settings = settings;
        else if (ev.action.isKey()) this.bindings.set(ev.action.id, { action: ev.action, settings });
        await ev.action.setSettings(settings);
      }
      if (!settings.commandID || !this.accepts(settings.commandID) || !settings.projectID) throw new Error("Choose a stable command in the property inspector.");
      const argument = settings.value !== undefined ? { value: settings.value } : settings.page !== undefined ? { page: settings.page } : settings.text ? { text: settings.text } : undefined;
      await client.execute(settings.commandID, settings.projectID, argument);
      // The studio's result/snapshot drives tally. A key press never sets LIVE.
      await this.renderAll();
    } catch (error) {
      await ev.action.showAlert();
      await sendToInspector({ error: error instanceof Error ? error.message : "The command was rejected." }, undefined, true);
    }
  }
  override onKeyUp(ev: KeyUpEvent<Settings>): void { this.held.delete(ev.action.id); }
  override async onPropertyInspectorDidAppear(ev: PropertyInspectorDidAppearEvent<Settings>): Promise<void> {
    noteInspector(ev.action);
    await this.inspector(ev.action, undefined, true);
  }
  override async onSendToPlugin(ev: SendToPluginEvent<JsonValue, Settings>): Promise<void> {
    noteInspector(ev.action);
    const payload = ev.payload as { operation?: string; commandID?: string; value?: number; page?: number; text?: string } | null;
    if (!payload) return;
    try {
      let updatedSettings: Settings | undefined;
      if (payload.operation === "open") await openStream();
      if (payload.operation === "refresh") { if (client.status === "Connected") await client.refreshCatalog(); else client.reconnectNow(); }
      if (payload.operation === "bind") {
        if (!payload.commandID || !this.accepts(payload.commandID) || !client.snapshot || !client.capabilities.has(payload.commandID)) throw new Error("Select a command from the current studio catalog.");
        const command = client.capabilities.get(payload.commandID)!;
        if (command.id.startsWith("unavailable.")) throw new Error(command.unavailableReason ?? "This capability is not supported by the studio.");
        if (command.kind === "value" && (payload.value === undefined || !Number.isFinite(payload.value) || payload.value < 0 || payload.value > 1)) throw new Error("Choose a normalized value from 0 to 1.");
        if (command.argument === "page" && (payload.page === undefined || !Number.isSafeInteger(payload.page) || payload.page < 0 || payload.page > 100000)) throw new Error("Choose a PDF page from 1 to 100001.");
        if (command.argument === "source" && (!payload.text || !/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(payload.text))) throw new Error("Choose a registered camera or screen source.");
        if (command.argument === "text" && payload.text && (!payload.text.trim() || Buffer.byteLength(payload.text) > 512)) throw new Error("Marker text needs 1–512 UTF-8 bytes.");
        updatedSettings = { commandID: payload.commandID, projectID: client.snapshot.projectID,
          ...(command.kind === "value" ? { value: payload.value! } : {}),
          ...(command.argument === "page" ? { page: payload.page! } : {}),
          ...(["text", "source"].includes(command.argument ?? "") && payload.text ? { text: payload.text } : {}) };
        // Update in-memory binding immediately: Stream Deck does not echo
        // didReceiveSettings back to the plugin for its own setSettings call.
        const existing = this.bindings.get(ev.action.id);
        if (existing) existing.settings = updatedSettings;
        else if (ev.action.isKey()) this.bindings.set(ev.action.id, { action: ev.action, settings: updatedSettings });
        this.lastRender.delete(ev.action.id);
        await ev.action.setSettings(updatedSettings);
        await this.renderAll();
      }
      const forceReply = payload.operation === "hello" || payload.operation === "refresh" || payload.operation === "bind";
      await this.inspector(ev.action, updatedSettings, forceReply);
    } catch (error) {
      await sendToInspector({ error: error instanceof Error ? error.message : "The setting was rejected." }, ev.action, true);
    }
  }
  private async inspector(target = currentInspector(), knownSettings?: Settings, force = false): Promise<void> {
    if (!target || target.manifestId !== this.manifestId) return;
    const settings = knownSettings ?? this.bindings.get(target.id)?.settings ?? await target.getSettings();
    await sendToInspector({ status: client.status, projectID: client.snapshot?.projectID ?? "",
      settings, mode: "key", commands: [...client.capabilities.values()].filter(command => this.accepts(command.id)) }, target, force);
  }
  private async renderAll(): Promise<void> {
    if (this.rendering) { this.renderQueued = true; return; }
    this.rendering = true;
    try {
      do {
        this.renderQueued = false;
        if (this.isRunScene) {
          const visible = [...this.bindings.values()].flatMap(({ settings }) =>
            settings.projectID === client.snapshot?.projectID && settings.commandID && this.accepts(settings.commandID) && client.capabilities.has(settings.commandID)
              ? [settings.commandID.split(".")[1].toLowerCase()] : []);
          await client.subscribeScenePreviews(visible);
        }
        await Promise.all([...this.bindings].map(async ([id, binding]) => {
          if (typeof this.target === "string" && client.status === "Connected" && client.snapshot && client.capabilities.has(this.target)
              && (binding.settings.commandID !== this.target || binding.settings.projectID !== client.snapshot.projectID)) {
            binding.settings = { commandID: this.target, projectID: client.snapshot.projectID };
            await binding.action.setSettings(binding.settings);
          }
          const value = feedback(binding.settings, client.status, client.snapshot, client.capabilities);
          let title: string | undefined = value.title;
          let image: string | undefined;
          if (this.isRunScene) {
            const command = client.capabilities.get(binding.settings.commandID ?? "");
            if (command && this.accepts(command.id) && binding.settings.projectID === client.snapshot?.projectID && client.status === "Connected") {
              title = command.target?.name ?? command.title.replace(/^Run /, "");
              image = client.scenePreviews.get(command.id.split(".")[1].toLowerCase());
              if (image) image = "data:image/jpeg;base64," + image;
            } else if (!binding.settings.commandID) title = "Run Scene";
          } else if (this.name === "command") {
            image = keyImage(value);
          } else {
            title = undefined;
            image = actionImage(this.name, value);
          }
          const previous = this.lastRender.get(id);
          if (!previous || previous.title !== title) await binding.action.setTitle(title && title.length > 45 ? title.slice(0, 42) + "…" : title);
          if (!previous || previous.image !== image) await binding.action.setImage(image);
          this.lastRender.set(id, { title, image });
        }));
      } while (this.renderQueued);
    } finally { this.rendering = false; }
  }
}

type DialBinding = { action: DialAction<Settings>; settings: Settings; ticks: number; busy: boolean; timer?: NodeJS.Timeout; held: boolean; lastRender?: string };
function selectorCommands(category: string | undefined) {
  if (category === "Layers") return [...client.capabilities.values()].filter(command => /^scene\.[^.]+\.layer\.[^.]+\.visibility$/.test(command.id));
  if (category === "Overlays") return [...client.capabilities.values()].filter(command => /^overlay\.[^.]+\.visibility$/.test(command.id));
  if (category === "Sound") return [...client.capabilities.values()].filter(command => /^sound\.[^.]+\.trigger$/.test(command.id));
  // Prefer direct `scene.<id>.run` commands so pressing the selector dial
  // switches Program immediately; fall back to `.select` for older catalogs.
  const runScenes = [...client.capabilities.values()].filter(command => /^scene\.[^.]+\.run$/.test(command.id));
  return runScenes.length ? runScenes : [...client.capabilities.values()].filter(command => /^scene\.[^.]+\.select$/.test(command.id));
}
async function dialInspector(manifestID: string | undefined, mode: "level" | "selector",
                             target = currentInspector(), knownSettings?: Settings, force = false) {
  if (!target || target.manifestId !== manifestID) return;
  const settings = knownSettings ?? await target.getSettings() as Settings;
  const commands = mode === "level" ? [...client.capabilities.values()].filter(command => command.kind === "value") : selectorCommands(settings.category);
  await sendToInspector({ status: client.status, projectID: client.snapshot?.projectID ?? "", settings, commands, mode }, target, force);
}
async function configureDial(ev: SendToPluginEvent<JsonValue, Settings>, mode: "level" | "selector",
                             onSettingsUpdated: (id: string, next: Settings) => Promise<void>) {
  noteInspector(ev.action);
  const payload = ev.payload as { operation?: string; commandID?: string; category?: string; step?: number } | null;
  if (!payload) return;
  try {
    let updatedSettings: Settings | undefined;
    if (payload.operation === "open") await openStream();
    if (payload.operation === "refresh") { if (client.status === "Connected") await client.refreshCatalog(); else client.reconnectNow(); }
    if (payload.operation === "selector-category" && mode === "selector") {
      if (!["Scenes", "Layers", "Overlays", "Sound"].includes(payload.category ?? "")) throw new Error("Choose a supported selector category.");
      const settings = await ev.action.getSettings();
      // Changing category clears the old binding; selecting a resource is
      // the explicit step that binds the active project.
      updatedSettings = { category: payload.category!, ...(settings.projectID ? { projectID: settings.projectID } : {}) };
      await ev.action.setSettings(updatedSettings);
      await onSettingsUpdated(ev.action.id, updatedSettings);
    }
    if (payload.operation === "bind") {
      const command = payload.commandID ? client.capabilities.get(payload.commandID) : undefined;
      if (!command || !client.snapshot || (mode === "level" && command.kind !== "value")) throw new Error("Choose a supported target from the current studio catalog.");
      const category = ["Scenes", "Layers", "Overlays", "Sound"].includes(payload.category ?? "") ? payload.category : "Scenes";
      if (mode === "selector" && !selectorCommands(category).some(candidate => candidate.id === command.id)) throw new Error("Choose a scene, layer, overlay, or sound from the selected category.");
      const step = payload.step ?? 0.01;
      if (!Number.isFinite(step) || step < 0.001 || step > 0.25) throw new Error("Dial step must be normalized from 0.001 to 0.25.");
      updatedSettings = { commandID: command.id, projectID: client.snapshot.projectID, ...(mode === "level" ? { step } : { category }) };
      await ev.action.setSettings(updatedSettings);
      await onSettingsUpdated(ev.action.id, updatedSettings);
    }
    const forceReply = payload.operation === "hello" || payload.operation === "refresh" || payload.operation === "bind" || payload.operation === "selector-category";
    await dialInspector(ev.action.manifestId, mode, ev.action, updatedSettings, forceReply);
  } catch (error) { await sendToInspector({ error: error instanceof Error ? error.message : "The dial setting was rejected." }, ev.action, true); }
}

@action({ UUID: "com.joeblau.stream-studio.level" })
class StudioLevelAction extends SingletonAction<Settings> {
  protected bindings = new Map<string, DialBinding>();
  constructor() {
    super();
    client.on("change", () => {
      for (const binding of this.bindings.values()) {
        if (client.status !== "Connected" || binding.settings.projectID !== client.snapshot?.projectID) { clearTimeout(binding.timer); binding.timer = undefined; binding.ticks = 0; binding.held = false; }
      }
      void this.renderAll().catch(() => {});
      const active = currentInspector();
      void dialInspector(this.manifestId, "level", active, active ? this.bindings.get(active.id)?.settings : undefined).catch(() => {});
    });
    client.on("tick", () => { void this.renderAll().catch(() => {}); });
  }
  override async onWillAppear(ev: WillAppearEvent<Settings>) {
    if (!ev.action.isDial()) return;
    this.remove(ev.action.id);
    this.bindings.set(ev.action.id, { action: ev.action, settings: ev.payload.settings, ticks: 0, busy: false, held: false });
    await ev.action.setFeedbackLayout("$B1"); await this.renderAll();
  }
  override onWillDisappear(ev: WillDisappearEvent<Settings>) { this.remove(ev.action.id); }
  protected remove(id: string) { clearTimeout(this.bindings.get(id)?.timer); this.bindings.delete(id); resetInspectorCache(id); }
  deviceDisconnected(deviceID: string) { for (const [id, binding] of this.bindings) if (binding.action.device.id === deviceID) this.remove(id); }
  override async onDidReceiveSettings(ev: DidReceiveSettingsEvent<Settings>) {
    const binding = this.bindings.get(ev.action.id);
    if (binding) { clearTimeout(binding.timer); binding.timer = undefined; binding.ticks = 0; binding.settings = ev.payload.settings; binding.lastRender = undefined; }
    await this.renderAll(); await dialInspector(this.manifestId, "level", undefined, ev.payload.settings);
  }
  override onDialRotate(ev: DialRotateEvent<Settings>) {
    const binding = this.bindings.get(ev.action.id);
    if (!binding || !Number.isSafeInteger(ev.payload.ticks) || Math.abs(ev.payload.ticks) > 127) return;
    binding.ticks = Math.max(-1024, Math.min(1024, binding.ticks + ev.payload.ticks)); this.schedule(binding);
  }
  private schedule(binding: DialBinding) {
    if (binding.busy || binding.timer) return;
    binding.timer = setTimeout(() => { binding.timer = undefined; void this.flush(binding); }, 50);
  }
  private async flush(binding: DialBinding) {
    if (this.bindings.get(binding.action.id) !== binding || !binding.ticks) return;
    const ticks = binding.ticks; binding.ticks = 0; binding.busy = true;
    try {
      const { commandID, projectID } = binding.settings;
      if (!commandID || !projectID) throw new Error("Choose a stable audio level target.");
      const step = binding.settings.step ?? 0.01;
      if (!Number.isFinite(step) || step < 0.001 || step > 0.25) throw new Error("Configure a valid dial step.");
      // Relative deltas resolve against host state in dispatcher order, so
      // two encoders controlling one channel do not overwrite each other.
      await client.execute(commandID, projectID, { delta: Math.max(-1, Math.min(1, ticks * step)) });
    } catch (error) { binding.ticks = 0; await this.alert(binding, error); }
    finally { binding.busy = false; if (binding.ticks && this.bindings.get(binding.action.id) === binding) this.schedule(binding); }
  }
  protected async alert(binding: DialBinding, error: unknown) {
    if (this.bindings.get(binding.action.id) !== binding) return;
    await binding.action.showAlert(); await sendToInspector({ error: error instanceof Error ? error.message : "The dial command was rejected." }, undefined, true);
  }
  override async onDialDown(ev: DialDownEvent<Settings>) {
    const binding = this.bindings.get(ev.action.id); if (!binding || binding.held) return;
    binding.held = true; await this.mute(binding);
  }
  override onDialUp(ev: DialUpEvent<Settings>) { const binding = this.bindings.get(ev.action.id); if (binding) binding.held = false; }
  override async onTouchTap(ev: TouchTapEvent<Settings>) {
    const binding = this.bindings.get(ev.action.id); if (!binding) return;
    if (!ev.payload.hold) { await this.mute(binding); return; }
    try {
      if (!binding.settings.commandID || !binding.settings.projectID) throw new Error("Choose an audio level target.");
      await client.execute(binding.settings.commandID, binding.settings.projectID, { value: 0.5 });
    } catch (error) { await this.alert(binding, error); }
  }
  private async mute(binding: DialBinding) {
    try {
      const { commandID, projectID } = binding.settings;
      if (!commandID?.endsWith(".gain") || !projectID) throw new Error("Choose an audio target with a mute command.");
      await client.execute(commandID.replace(/\.gain$/, ".mute"), projectID);
    } catch (error) { await this.alert(binding, error); }
  }
  override async onPropertyInspectorDidAppear(ev: PropertyInspectorDidAppearEvent<Settings>) {
    noteInspector(ev.action);
    await dialInspector(this.manifestId, "level", ev.action, this.bindings.get(ev.action.id)?.settings, true);
  }
  override async onSendToPlugin(ev: SendToPluginEvent<JsonValue, Settings>) {
    await configureDial(ev, "level", async (id, next) => {
      const binding = this.bindings.get(id);
      if (binding) { clearTimeout(binding.timer); binding.timer = undefined; binding.ticks = 0; binding.settings = next; binding.lastRender = undefined; }
      await this.renderAll();
    });
  }
  private async renderAll() {
    await Promise.all([...this.bindings.values()].map(async binding => {
      const { commandID, projectID } = binding.settings;
      const capability = commandID ? client.capabilities.get(commandID) : undefined;
      const value = commandID ? client.snapshot?.values?.[commandID] : undefined;
      const muted = commandID ? client.snapshot?.mutes?.[commandID] : undefined;
      const usable = client.status === "Connected" && projectID === client.snapshot?.projectID && capability?.kind === "value" && value !== undefined;
      const title = usable ? capability.title : client.status !== "Connected" ? client.status : projectID !== client.snapshot?.projectID ? "Project changed" : "Missing level target";
      const payload = { title, value: usable ? `${Math.round(value * 200)}%${muted ? " · MUTED" : ""}` : "Unavailable", indicator: usable ? value * 100 : 0 };
      const encoded = JSON.stringify(payload); if (binding.lastRender === encoded) return; binding.lastRender = encoded;
      await binding.action.setFeedback(payload);
    }));
  }
}

@action({ UUID: "com.joeblau.stream-studio.selector" })
class StudioSelectorAction extends SingletonAction<Settings> {
  private bindings = new Map<string, { action: DialAction<Settings>; settings: Settings; held: boolean; lastRender?: string }>();
  constructor() {
    super();
    client.on("change", () => {
      void this.renderAll().catch(() => {});
      const active = currentInspector();
      void dialInspector(this.manifestId, "selector", active, active ? this.bindings.get(active.id)?.settings : undefined).catch(() => {});
    });
    client.on("tick", () => { void this.renderAll().catch(() => {}); });
  }
  override async onWillAppear(ev: WillAppearEvent<Settings>) {
    if (!ev.action.isDial()) return;
    this.bindings.set(ev.action.id, { action: ev.action, settings: ev.payload.settings, held: false });
    await ev.action.setFeedbackLayout("$A1"); await this.renderAll();
  }
  override onWillDisappear(ev: WillDisappearEvent<Settings>) { this.bindings.delete(ev.action.id); resetInspectorCache(ev.action.id); }
  deviceDisconnected(deviceID: string) { for (const [id, binding] of this.bindings) if (binding.action.device.id === deviceID) { this.bindings.delete(id); resetInspectorCache(id); } }
  override async onDidReceiveSettings(ev: DidReceiveSettingsEvent<Settings>) {
    const binding = this.bindings.get(ev.action.id); if (binding) { binding.settings = ev.payload.settings; binding.lastRender = undefined; }
    await this.renderAll(); await dialInspector(this.manifestId, "selector", undefined, ev.payload.settings);
  }
  override async onDialRotate(ev: DialRotateEvent<Settings>) {
    const binding = this.bindings.get(ev.action.id); if (!binding || !Number.isSafeInteger(ev.payload.ticks) || Math.abs(ev.payload.ticks) > 127 || !ev.payload.ticks) return;
    if (client.status !== "Connected" || binding.settings.projectID !== client.snapshot?.projectID) { await binding.action.showAlert(); return; }
    const candidates = selectorCommands(binding.settings.category); if (!candidates.length) { await binding.action.showAlert(); return; }
    const index = candidates.findIndex(command => command.id === binding.settings.commandID);
    const next = index < 0 ? (ev.payload.ticks > 0 ? 0 : candidates.length - 1) : ((index + ev.payload.ticks) % candidates.length + candidates.length) % candidates.length;
    binding.settings = { ...binding.settings, commandID: candidates[next]!.id };
    binding.lastRender = undefined;
    await binding.action.setSettings(binding.settings); await this.renderAll();
  }
  override async onDialDown(ev: DialDownEvent<Settings>) { const binding = this.bindings.get(ev.action.id); if (!binding || binding.held) return; binding.held = true; await this.activate(binding); }
  override onDialUp(ev: DialUpEvent<Settings>) { const binding = this.bindings.get(ev.action.id); if (binding) binding.held = false; }
  override async onTouchTap(ev: TouchTapEvent<Settings>) { const binding = this.bindings.get(ev.action.id); if (binding && !ev.payload.hold) await this.activate(binding); }
  private async activate(binding: { action: DialAction<Settings>; settings: Settings }) {
    try { if (!binding.settings.commandID || !binding.settings.projectID) throw new Error("Choose a stable selector target."); await client.execute(binding.settings.commandID, binding.settings.projectID); }
    catch { await binding.action.showAlert(); }
  }
  override async onPropertyInspectorDidAppear(ev: PropertyInspectorDidAppearEvent<Settings>) {
    noteInspector(ev.action);
    await dialInspector(this.manifestId, "selector", ev.action, this.bindings.get(ev.action.id)?.settings, true);
  }
  override async onSendToPlugin(ev: SendToPluginEvent<JsonValue, Settings>) {
    await configureDial(ev, "selector", async (id, next) => {
      const binding = this.bindings.get(id);
      if (binding) { binding.settings = next; binding.lastRender = undefined; }
      await this.renderAll();
    });
  }
  private async renderAll() {
    await Promise.all([...this.bindings.values()].map(async binding => {
      if (client.status !== "Connected") binding.held = false;
      const value = feedback(binding.settings, client.status, client.snapshot, client.capabilities);
      const payload = { title: value.title, value: value.badge, icon: actionImage("selector", value) };
      const encoded = JSON.stringify(payload); if (binding.lastRender === encoded) return; binding.lastRender = encoded;
      await binding.action.setFeedback(payload);
    }));
  }
}
@action({ UUID: "com.joeblau.stream-studio.open" })
class OpenStudioAction extends SingletonAction {
  override async onKeyDown(ev: KeyDownEvent): Promise<void> {
    if (!await openStream()) await ev.action.showAlert();
  }
}
const runScene = new StudioCommandAction("run-scene", /^scene\.[^.]+\.run$/);
client.on("scenePreviews", () => runScene.refresh(false));
const commandActions = [
  new StudioCommandAction("command"),
  runScene,
  new StudioCommandAction("next-scene", "scene.runNext"),
  new StudioCommandAction("previous-scene", "scene.runPrevious"),
  new StudioCommandAction("mute-mic", "audio.microphone.mute"),
  new StudioCommandAction("show-comment", "comments.show"),
  new StudioCommandAction("show-last-comment", "comments.showLast"),
  new StudioCommandAction("hide-comment", "comments.hide"),
  new StudioCommandAction("play-music", /^playlist\.[^.]+\.play$/),
  new StudioCommandAction("pause-music", /^playlist\.[^.]+\.pause$/),
];
client.on("change", () => commandActions.forEach(action => action.refresh(true)));
client.on("tick", () => commandActions.forEach(action => action.refresh(false)));
const levelAction = new StudioLevelAction();
const selectorAction = new StudioSelectorAction();
commandActions.forEach(action => streamDeck.actions.registerAction(action));
streamDeck.actions.registerAction(levelAction);
streamDeck.actions.registerAction(selectorAction);
streamDeck.actions.registerAction(new OpenStudioAction());
streamDeck.devices.onDeviceDidDisconnect(ev => { commandActions.forEach(action => action.deviceDisconnected(ev.device.id)); levelAction.deviceDisconnected(ev.device.id); selectorAction.deviceDisconnected(ev.device.id); });
streamDeck.system.onApplicationDidLaunch(() => client.reconnectNow());
// Stream delivers its one-time pairing code as streamdeck://plugins/message/com.joeblau.stream-studio/pair?code=…
streamDeck.system.onDidReceiveDeepLink(ev => {
  if (ev.url.path === "/pair") client.receivePairingCode(ev.url.queryParameters.get("code") ?? "");
});
streamDeck.system.onSystemDidWakeUp(() => client.reconnectNow());
process.on("SIGTERM", () => { client.close(); process.exit(0); });
process.on("SIGINT", () => { client.close(); process.exit(0); });
void streamDeck.connect().then(() => client.start());
