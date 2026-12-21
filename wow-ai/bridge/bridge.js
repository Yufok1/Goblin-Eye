#!/usr/bin/env node
'use strict';
require('./runtime-storage').activate();
// WoW AI bridge: the half of WoWAI that lives outside the game.
//
//   OUT  capture.ps1 screen-captures the addon's pixel strip -> one or more
//        {session, chat, id, cwd, flags, text} records per frame
//        (fallback: the game's SavedVariables file, written on /reload)
//   RUN  the chat's agent (Claude, Codex, Kilo, Grok, Antigravity or Hermes; see agents.js) headless
//        in the chat's folder, streaming progress. Each chat is its own agent
//        session; up to maxParallel run at once.
//   IN   we write the latest reply/status of every chat into every
//        WoWAI_S### slot addon (the game loads a fresh one from a timer),
//        flip a signal .wav per message, and also write Inbox.lua for the
//        reload path.
//
// Zero npm dependencies. Run with npm start or `node bridge.js`.
//   --once            handle one pending SavedVariables prompt and exit
//   --inject "text"   pretend the strip said this and exit when done
//   --agent <id>      agent for --inject (default: "agent" in config.json)
//   --project <dir>   default folder for chats that haven't picked one
//
// Like the agent CLIs themselves, the bridge works in the folder it was started
// from: `cd my-project && wow-ai` makes my-project the default for every chat
// that hasn't chosen its own with /wow-ai cd. Started from inside this repo (npm
// start), it falls back to defaultCwd in config.json.

const fs = require('fs');
const path = require('path');
const readline = require('readline');
const { spawn } = require('child_process');
const P = require('./protocol'); // the pure protocol code, unit-tested in tests/bridge_test.js
const A = require('./agents');   // how each agent is launched and read, unit-tested in tests/agents_test.js
const Continuity = require('./continuity');
const Themes = require('./theme-studio');

const HERE = __dirname;
const CONFIG_FILE = path.join(HERE, 'config.json');
const STATE_FILE = path.join(HERE, 'state.json');
const LOG_FILE = path.join(HERE, 'bridge.log');
const TMP_DIR = path.join(HERE, 'tmp'); // prompt files for agents that read the prompt from disk

const Research = require('./research');
const {SnapshotWriter} = require('./publisher');
const Files = require('./fs-retry');
const {shouldBeat, noteActivity, activitySnapshot} = require('./activity');
const {findReply} = require('./speech');
const {CompanionClient} = require('./companion-client');
const {randomUUID} = require('crypto');
const argv = process.argv.slice(2);
if (argv.includes('--help') || argv.includes('-h')) {
  console.log('wow-ai [--project <dir>] [--once] [--inject "text" [--agent <id>]]\n\n' +
    'Runs the WoW AI bridge. Chats without a folder of their own work in <dir>,\n' +
    'or in the folder you started it from, or in defaultCwd from bridge/config.json.\n' +
    `Agents: ${A.agentIds().join(', ')} (the default is "agent" in config.json; chats pick with /wow-ai agent).`);
  process.exit(0);
}
let cfg;
try { cfg = JSON.parse(fs.readFileSync(CONFIG_FILE, 'utf8')); }
catch (e) {
  console.error(`Cannot read ${CONFIG_FILE} (${e.message}).\nRun "node setup.js" in the wow-ai folder first.`);
  process.exit(2); // the supervisor doesn't restart on 2
}
try {
  for (const field of ['addonDir', 'inboxFile']) if (cfg[field]) {
    const target = path.resolve(HERE, cfg[field]);
    require('./runtime-storage').validateRoot(target);
    let existing = target;
    while (!fs.existsSync(existing) && path.dirname(existing) !== existing) existing = path.dirname(existing);
    require('./runtime-storage').validateRoot(fs.realpathSync(existing));
  }
} catch (error) { console.error(error.message); process.exit(2); }
const once = argv.includes('--once');
// Acquire before reading or pruning state, transcripts, or publishing any slots.
try { process.on('exit',require('./instance-lock').acquire(path.join(HERE,'bridge.lock'))); }
catch(e) {console.error(e.message);process.exit(2);}
const injectIdx = argv.indexOf('--inject');
const inject = injectIdx >= 0 ? argv[injectIdx + 1] : null;
const agentIdx = argv.indexOf('--agent');
const injectAgent = agentIdx >= 0 ? argv[agentIdx + 1] : '';
const exitWhenIdle = once || inject !== null;
const speechAcks = [];
const controlAcks = [];
const connectionReports = [];
let connectionCheckRunning = false;
const Models = require('./models');
let companionPublishing = false;
const companion = new CompanionClient({log,onChange:()=>{if(companionPublishing&&!exitWhenIdle)publishNow();}});
const {catalog,speech} = companion;
process.on('exit',()=>companion.close());

// The agent chats use unless they pick their own (/wow-ai agent, "agent=" flag).
const DEFAULT_AGENT = A.normalizeAgent(cfg.agent || A.DEFAULT_AGENT);
if (!DEFAULT_AGENT) {
  console.error(`"agent": "${cfg.agent}" in ${CONFIG_FILE} is not one of ${A.agentIds().join(', ')}.`);
  process.exit(2);
}

// Default folder: --project, else the folder we were started from (unless that is
// this repo, i.e. npm start), else the configured one.
const REPO = path.dirname(HERE);
function insideRepo(dir) {
  const rel = path.relative(REPO, dir);
  return rel === '' || (!rel.startsWith('..') && !path.isAbsolute(rel));
}
const projectIdx = argv.indexOf('--project');
const DEFAULT_CWD = path.resolve(
  projectIdx >= 0 && argv[projectIdx + 1] ? argv[projectIdx + 1]
    : process.env.WOW_AI_PROJECT ? process.env.WOW_AI_PROJECT
    : !insideRepo(process.cwd()) ? process.cwd()
    : cfg.defaultCwd || process.cwd());
const DEFAULT_CWD_SOURCE = projectIdx >= 0 ? '--project' : process.env.WOW_AI_PROJECT ? 'WOW_AI_PROJECT'
  : !insideRepo(process.cwd()) ? 'started here' : 'config.json';

// Local relocation aliases preserve existing in-game chat folder choices.
const resolveCwd = raw => {
  const resolved = P.resolveCwd(raw, DEFAULT_CWD);
  const aliases = cfg.cwdAliases || {};
  const previous = Object.keys(aliases).find(key => P.sameFolder(key, resolved));
  return previous ? path.resolve(aliases[previous]) : resolved;
};
const { sameFolder } = P;
// Subfolders of the default folder, for the "folder not found" hint.
function siblingFolders() {
  try {
    return fs.readdirSync(DEFAULT_CWD, { withFileTypes: true })
      .filter(d => d.isDirectory() && !d.name.startsWith('.') && d.name !== 'node_modules')
      .map(d => d.name).sort().slice(0, 30);
  } catch { return []; }
}

const SLOTS = cfg.slots || 200;
const MAX_PARALLEL = cfg.maxParallel || 3;
const cap = Object.assign({ enabled: true, processName: 'WowB', cellPx: 4, cellsPerRow: 200, maxRows: 48, intervalMs: 250 }, cfg.capture || {});
// The game-side files. A config.json written for the addon's old name
// (WoWClaude) still works: the paths are derived from addonDir instead.
const INBOX_FILE = cfg.inboxFile && !/WoWClaude/.test(cfg.inboxFile) ? cfg.inboxFile : path.join(cfg.addonDir || '', 'WoWAI', 'Inbox.lua');
const SAVED_VARS = String(cfg.savedVariablesFile || '').replace(/WoWClaude\.lua$/, 'WoWAI.lua');

let state = readJson(STATE_FILE, { lastId: 0, sessions: {}, handled: {} });
if (!state.handled) state.handled = {};
if (!state.sessions) state.sessions = {};
// The old shared CLI home has different session stores. Keep chat transcripts
// and task checkpoints, but use a new provider handle in the isolated home.
require('./runtime-storage').resetSessions(state);
if (!state.pending) state.pending = {};
// Older versions stored handled[session] as "highest id so far"; expand to a map.
for (const [k, v] of Object.entries(state.handled)) {
  if (typeof v === 'number') {
    const m = {};
    for (let i = 1; i <= v; i++) m[i] = 1;
    state.handled[k] = m;
  }
}

// Bridge-side transcripts. The beta client sometimes wipes addon saved data; since
// every prompt and reply passes through here, this copy lets the addon recover.
const TRANSCRIPT_FILE = path.join(HERE, 'transcripts.json');
let transcripts = readJson(TRANSCRIPT_FILE, { chats: {}, tokens: {} });
if (!transcripts.chats) transcripts.chats = {};
if (!transcripts.tokens) transcripts.tokens = {};
if (P.pruneStale(state, transcripts)) { saveState(); saveTranscripts(); }
let pendingRestore = null;

function saveTranscripts() {
  try { atomicWrite(TRANSCRIPT_FILE, JSON.stringify(transcripts)); } catch (e) { log('could not save transcripts:', e.message); }
}

// Chats the player deleted in game while a run for them was still going: the
// run's late progress and reply must not recreate the transcript.
const forgotten = new Set();

function noteMessage(job, role, text, macros) {
  if (!job.chat) return;
  if (role === 'user') forgotten.delete(job.chat);
  else if (forgotten.has(job.chat)) return;
  const c = transcripts.chats[job.chat] = transcripts.chats[job.chat] || { id: job.chat, name: '', cwd: job.cwd, messages: [] };
  if (job.name) c.name = job.name;
  if (job.cwd) c.cwd = job.cwd;
  if (role === 'user') { c.agent=job.agent; c.options=Models.parseOptions(job.options); }
  const m = { role, text: String(text ?? ''), id: job.id, session: job.session || '', t: Math.floor(Date.now() / 1000) };
  if (role === 'system' && job.finishStatus) m.status = job.finishStatus;
  if (job.research) m.research = job.research;
  if (role === 'assistant') m.resources = Research.urls(text);
  if (role === 'assistant' && macros?.length) m.macros = macros;
  if (role === 'assistant' && job.agent) m.agent = job.agent;
  if (role === 'assistant' && job.speech_key) m.speech_key = job.speech_key;
  Continuity.remember(c, m, role === 'assistant' ? job.taskCheckpoint : null);
  c.updated = Date.now();
  saveTranscripts();
}

// First message from an addon session token we haven't seen: its saved data is
// fresh (or reset), so offer everything we know once, in the next publish.
function maybeOfferRestore(job) {
  if (!job.session || transcripts.tokens[job.session]) return;
  transcripts.tokens[job.session] = Date.now();
  const chats = Object.values(transcripts.chats)
    .filter(c => c.id !== job.chat && c.messages.length)
    .sort((a, b) => (b.updated || 0) - (a.updated || 0))
    .slice(0, 16)
    .map(c => ({ id: c.id, name: c.name, cwd: c.cwd, agent:c.agent, options:c.options, messages: c.messages.slice(-40) }));
  saveTranscripts();
  if (chats.length) {
    pendingRestore = { token: job.session, chats };
    log(`new addon session ${job.session}: offering ${chats.length} chat(s) to restore`);
  }
}

// The player deleted a chat in game. Drop everything we keep for it, so the next
// restore doesn't bring it back and its id can't resume the old agent session.
function forgetChat(job) {
  if (!job.chat) return;
  const had = !!transcripts.chats[job.chat];
  delete transcripts.chats[job.chat];
  forgotten.add(job.chat);
  delete state.sessions[sessKey(job)];
  delete state.sessions[chatKey(job)];
  if (state.sessionCwd) delete state.sessionCwd[sessKey(job)];
  if (state.sessionAgent) delete state.sessionAgent[sessKey(job)];
  if (state.sessionSettings) delete state.sessionSettings[sessKey(job)];
  catalog.views.delete(job.chat);
  if (pendingRestore) pendingRestore.chats = pendingRestore.chats.filter(c => c.id !== job.chat);
  saveTranscripts();
  log(`#${job.id}${job.session ? '@' + job.session : ''} forgot chat ${job.chat}${had ? '' : ' (nothing stored)'}`);
}

let lastMtime = 0;
const running = new Map(); // chatKey -> { job, child }
const queued = new Map();  // chatKey -> job waiting for that chat (or for a free parallel slot)
const live = new Map();    // chatKey -> latest record shown to the game
let lastPublish = 0;
let publishTimer = null;
const snapshotWriter = new SnapshotWriter();

// ---------------------------------------------------------------------------
// Small utilities
// ---------------------------------------------------------------------------

function readJson(file, fallback) {
  try { return JSON.parse(fs.readFileSync(file, 'utf8')); } catch { return fallback; }
}

function saveState() {
  atomicWrite(STATE_FILE, JSON.stringify(state, null, 2));
}

function log(...parts) {
  const line = `[${new Date().toISOString()}] ${parts.join(' ')}`;
  console.log(line);
  try { Files.appendBounded(LOG_FILE, line + '\n'); } catch {}
}

const { pad3, chatKey, sessKey, SILENT_WAV } = P;
const receiveStrip = P.createStripReceiver();
const slotNumber = id => P.slotNumber(id, SLOTS);
const alreadyHandled = job => P.alreadyHandled(state, job);
const markHandled = job => P.markHandled(state, job);

function atomicWrite(file, content) {
  const tmp = file + '.tmp';
  fs.writeFileSync(tmp, content);
  Files.renameSync(tmp, file);
}

// Stop a run and whatever it spawned (an npm launcher runs the real binary as a
// child of its own; on Windows a plain kill would leave that one going).
function killTree(child) { return A.killTree(child); }

// ---------------------------------------------------------------------------
// What the game reads
// ---------------------------------------------------------------------------

// Map layers the agent drew (see protocol.js, "Map layers"). The bridge is the source of
// truth; slot files carry the whole set while the game may not have it yet: for a
// while after it changes, and after every hello (a fresh or wiped client).
if (!state.map) state.map = P.newMap();
const MAP_DIR = path.join(HERE, 'mapjobs');
// Every publish rewrites all slot files, so the map rides along only for a short
// while, and on progress publishes only while it is small.
const MAP_SHARE_MS = 3 * 60 * 1000;
const MAP_PROGRESS_MAX = 20000;
let mapShareUntil = Object.keys(state.map.layers).length ? Date.now() + MAP_SHARE_MS : 0;
let mapLuaCache = { version: -1, epoch: '', text: '' };
function mapLuaSize() {
  if (mapLuaCache.version !== state.map.version || mapLuaCache.epoch !== state.map.epoch) {
    mapLuaCache = { version: state.map.version, epoch: state.map.epoch, text: P.luaMap(state.map) };
  }
  return mapLuaCache.text.length;
}

function mapFileFor(job) {
  return path.join(MAP_DIR, `${String(job.chat || 'default').replace(/[^\w-]/g, '_')}-${job.id}.jsonl`);
}

// Collect what the run asked for (its map file, then ```wowmap blocks in its
// reply), apply it, and return the reply text without the blocks plus a note
// for the reply, if anything was asked.
function takeMapCommands(job, text) {
  const file = mapFileFor(job);
  let cmds = [], errors = [];
  try {
    const r = P.parseMapFile(fs.readFileSync(file, 'utf8'));
    cmds = r.cmds; errors = r.errors;
  } catch {}
  try { fs.unlinkSync(file); } catch {}
  const blocks = P.extractMapBlocks(text);
  cmds.push(...blocks.cmds);
  errors.push(...blocks.errors);
  if (!cmds.length && !errors.length) return { text: blocks.text, note: '' };
  const { changed, notes } = P.applyMapCommands(state.map, cmds);
  if (changed) { saveState(); mapShareUntil = Date.now() + MAP_SHARE_MS; }
  const all = [...notes, ...errors];
  log(`#${job.id} map: ${all.join('; ') || 'no change'} (version ${state.map.version})`);
  return { text: blocks.text, note: all.length ? `map: ${all.join('; ')}` : '' };
}

// Slot file / Inbox.lua body: see protocol.luaTable.
function slotFile(globalName, records, urgent = true, macroHistory) {
  const map = Date.now() < mapShareUntil && (urgent || mapLuaSize() <= MAP_PROGRESS_MAX) ? state.map : null;
  return P.luaTable(globalName, records, { cwd: DEFAULT_CWD, restore: pendingRestore, macroHistory, agent: DEFAULT_AGENT, agents: A.agentIds(), signInAgents: A.signInAgents(), map, speech:speech.info(), speechAcks, catalogs:catalog.wire(),controlAcks,connectionReports });
}

function addonInstalled() {
  return fs.existsSync(path.join(cfg.addonDir, 'WoWAI', 'WoWAI.toc'));
}

function slotsInstalled() {
  return fs.existsSync(path.join(cfg.addonDir, 'WoWAI_S001', 'Inbox.lua'));
}

// The game will load *some* unused slot next, so every slot gets the full picture.
// A missing addon folder (not installed yet, or the game folder moved) must not
// take the bridge down: capture and agent runs keep working, and the game just
// won't see replies until `node setup.js` has run and WoW was restarted.
let warnedNoAddon = false;
function publishNow(urgent = true, hello = false) {
  lastPublish = Date.now();
  const records = [...live.entries()].slice(-30).map(([key, record]) => {
    const active = running.get(key);
    return record.status === 'working' && active?.job.id === record.id
      ? {...record, activity: activitySnapshot(active.job)} : record;
  });
  const macroHistory = P.recentMacroOffers(transcripts.chats);
  const files = [{file:INBOX_FILE, data:slotFile('WoWAI_Inbox', records, urgent, macroHistory)}];
  if (slotsInstalled()) {
    const body = slotFile('WoWAI_SlotData', records, urgent, hello ? macroHistory : undefined);
    for (let i = 1; i <= SLOTS; i++) files.push({file:path.join(cfg.addonDir, 'WoWAI_S' + pad3(i), 'Inbox.lua'), data:body});
  }
  // Count committed snapshots, not coalesced callers or failed writes.
  return snapshotWriter.enqueue(files, {restore:pendingRestore}).then(result => {
    const restore = result.context.restore;
    if (restore && restore === pendingRestore && result.failures.length === 0 && restore.lastBatch !== result.batchId) {
      restore.lastBatch = result.batchId;
      restore.published = (restore.published || 0) + 1;
      if (restore.published >= 3) pendingRestore = null;
    }
    if (result.failures.length && !warnedNoAddon) {
      warnedNoAddon = true;
      log(`publish: ${result.failures.length} addon file write(s) failed (${result.failures[0].code || result.failures[0].message}); check addon folders and disk access`);
    }
    return result;
  });
}

// Final results publish immediately; progress is throttled. `key` is the chat
// (record.session is the agent's session id, a different thing).
function publish(key, record, urgent) {
  live.set(key, record);
  if (urgent) { if (publishTimer) { clearTimeout(publishTimer); publishTimer = null; } return publishNow(); }
  const wait = (cfg.progressWriteMs || 3000) - (Date.now() - lastPublish);
  if (wait <= 0) publishNow(false);
  else if (!publishTimer) publishTimer = setTimeout(() => { publishTimer = null; publishNow(false); }, wait);
}

function signal(kind, id, on) {
  const file = path.join(cfg.addonDir, 'WoWAI', kind, pad3(slotNumber(id)) + '.wav');
  try { atomicWrite(file, on ? SILENT_WAV : Buffer.alloc(0)); } catch {}
}

// Heartbeat: act/NNN/kk.wav flips valid for the k-th action of message NNN. The
// game polls the next one for free, so it can show "12 actions, last one 5 s ago"
// without spending a reply slot.
const ACT_MAX = cfg.actMax || 60;
function actFile(id, k) {
  return path.join(cfg.addonDir, 'WoWAI', 'act', pad3(slotNumber(id)), String(k).padStart(2, '0') + '.wav');
}
function resetBeats(id) {
  for (let k = 1; k <= ACT_MAX; k++) { try { atomicWrite(actFile(id, k), Buffer.alloc(0)); } catch {} }
}
function beat(job) {
  if (!shouldBeat(job)) return;
  if ((job.beats || 0) >= ACT_MAX) return;
  const next = (job.beats || 0) + 1;
  try { atomicWrite(actFile(job.id, next), SILENT_WAV); job.beats = next; }
  catch (error) { log(`activity signal #${job.id} failed (${error.code || 'write error'}); reply-channel activity remains available`); }
}

// Presence: every 30 s flip the next presence/NNNN.wav valid so the game can tell
// the bridge is alive without spending a slot. The counter persists across
// restarts so a filename is never reused while the game is still running; the
// files just ahead of the counter are kept empty so the game can't run ahead.
const PRESENCE_MAX = cfg.presenceMax || 2000;
function presenceFile(k) {
  return path.join(cfg.addonDir, 'WoWAI', 'presence', String(k).padStart(4, '0') + '.wav');
}
function presenceBeat() {
  if (!fs.existsSync(path.join(cfg.addonDir, 'WoWAI', 'presence'))) return;
  state.presence = ((state.presence || 0) % PRESENCE_MAX) + 1;
  const k = state.presence;
  try { atomicWrite(presenceFile(k), SILENT_WAV); } catch {}
  for (let j = 1; j <= 50; j++) {
    const n = ((k - 1 + j) % PRESENCE_MAX) + 1;
    try { atomicWrite(presenceFile(n), Buffer.alloc(0)); } catch {}
  }
  saveState();
}

// ---------------------------------------------------------------------------
// Inputs
// ---------------------------------------------------------------------------

// The reload path: the addon writes its outbox into SavedVariables on /reload.
function readOutbox() {
  let src;
  try { src = fs.readFileSync(SAVED_VARS, 'utf8'); } catch { return null; }
  return P.parseOutbox(src);
}

// The addon sends the player's in-game context (character, location, ...) with
// its hello and again whenever it changes; an empty one means "context off".
// It is kept in state.json so a restarted bridge still has it, and goes into
// the agent's system prompt on every run (see protocol.systemPrompt).
function setContext(job) {
  const text = String(job.ctx || '').replace(/\r/g, '').trim().slice(0, 2000);
  const prev = (state.context && state.context.text) || '';
  if (text === prev) return;
  state.context = text ? { text, at: Date.now(), session: job.session || '' } : null;
  saveState();
  const who = (text.split('\n').find(l => /^Character:/i.test(l)) || text.split('\n')[0] || '').slice(0, 100);
  log(`#${job.id}${job.session ? '@' + job.session : ''} game context ${text ? 'updated: ' + who : 'cleared'}`);
}

function gameContext() {
  if (cfg.gameContext === false) return '';
  return (state.context && state.context.text) || '';
}

// The addon/macro primer that goes into the system prompt with the context.
// Read on every run so edits count without a restart; "" in the config turns
// it off. Relative paths are taken from the repo (docs/WOW-ADDON-PRIMER.md).
const PRIMER_FILE = cfg.primerFile === undefined ? 'docs/WOW-ADDON-PRIMER.md' : cfg.primerFile;
let warnedNoPrimer = false;
function primer() {
  if (!PRIMER_FILE) return '';
  const file = path.resolve(REPO, PRIMER_FILE);
  try { return fs.readFileSync(file, 'utf8'); } catch (e) {
    if (!warnedNoPrimer) { warnedNoPrimer = true; log(`primer: cannot read ${file} (${e.code || e.message}); running without it`); }
    return '';
  }
}

// Persist newly allowed rules for an agent so they stick across bridge restarts.
// They go under agents.<id>.allowedTools; a config.json from before agents
// existed keeps Claude's list at the top level, which moves down on first write.
function allowRules(agentId, rules) {
  const current = new Set(A.agentConfig(cfg, agentId).allowedTools || []);
  const added = rules.filter(r => r && !current.has(r));
  if (!added.length) return [];
  const list = [...current, ...added];
  cfg.agents = cfg.agents || {};
  cfg.agents[agentId] = { ...(cfg.agents[agentId] || {}), allowedTools: list };
  try {
    const onDisk = JSON.parse(fs.readFileSync(CONFIG_FILE, 'utf8'));
    onDisk.agents = onDisk.agents || {};
    onDisk.agents[agentId] = { ...(onDisk.agents[agentId] || {}), allowedTools: list };
    if (agentId === 'claude') delete onDisk.allowedTools;
    atomicWrite(CONFIG_FILE, JSON.stringify(onDisk, null, 2) + '\n');
  } catch (e) { log('could not save config.json:', e.message); }
  return added;
}

// ---------------------------------------------------------------------------
// Running an agent
// ---------------------------------------------------------------------------

let voiceControlPending = false;
function rememberPending(job) {
  // Persist acceptance before queueing/spawning. A power loss must never turn
  // an accepted request back into a new instruction on the next startup.
  markHandled(job);
  state.pending[`${chatKey(job)}:${job.id}`] = { id:job.id, session:job.session, chat:job.chat, cwd:job.cwd, agent:job.agent, startedAt:job.startedAt };
  saveState();
}

function cancelJobs(control) {
  if (!Number.isSafeInteger(control.cancel) || control.cancel < 1 || control.cancel >= control.id) return;
  if (controlAcks.some(a => a.session === control.session && a.id === control.id)) return;
  const key = chatKey(control);
  markHandled(control);
  state.cancelledThrough = state.cancelledThrough || {};
  const previousCutoff = state.cancelledThrough[key] || 0;
  state.cancelledThrough[key] = Math.max(state.cancelledThrough[key] || 0, control.cancel);
  if (control.cancel > previousCutoff) {
    delete state.sessions[sessKey(control)];
    delete state.sessions[key];
  }
  saveState(); // Tombstone precedes killing, even if the process/PC exits now.
  const waiting = queued.get(key);
  if (waiting && waiting.id <= control.cancel) {
    queued.delete(key);
    finish(waiting, 'stopped', 'Stopped by you. Send a new message when ready.');
  }
  const current = running.get(key);
  if (current && current.job.id <= control.cancel && !current.job.finished) {
    current.job.cancelled = true;
    killTree(current.child);
  }
  controlAcks.push({session:control.session,id:control.id});
  if (controlAcks.length > 32) controlAcks.shift();
  publishNow().then(result => { if (result.written > 0 && !result.failures.length) signal('ack',control.id,true); });
  log(`#${control.id} stop chat ${control.chat} through #${control.cancel}`);
}

function settingsReport(job, text) {
  connectionReports.push({session: job.session, chat: job.chat, id: job.id, text});
  if (connectionReports.length > 16) connectionReports.shift();
}

async function checkConnection(job, request) {
  let text;
  if (connectionCheckRunning) {
    text = 'Bridge: another connection check is running. Try again when it finishes.';
  } else {
    connectionCheckRunning = true;
    let expectedBuild;
    try {
      expectedBuild = fs.readFileSync(path.join(HERE, '../addon/WoWAI/WoWAI.lua'), 'utf8')
        .match(/^local ADDON_BUILD = "([0-9a-f]{12})"$/m)?.[1];
    } catch {}
    try {
      text = await require('./connection-check').checkConnection({
        config: cfg, agent: A.normalizeAgent(request.agent) || DEFAULT_AGENT,
        options: request.options, cwd: resolveCwd(job.cwd), build: request.build, expectedBuild,
      });
    } catch (error) {
      log('connection check:', error.message);
      text = 'Bridge: the diagnostic could not start. See the bridge log.';
    } finally {
      connectionCheckRunning = false;
    }
  }
  settingsReport(job, text);
}

async function signIn(job, request) {
  const id = request.agent === '' ? DEFAULT_AGENT : A.normalizeAgent(request.agent);
  const text = await require('./agent-sign-in').openSignIn(id, {config: cfg, cwd: DEFAULT_CWD});
  settingsReport(job, text);
}

function submit(job) {
  if (job.cancel !== undefined) { cancelJobs(job); return; }
  if (alreadyHandled(job)) return;
  if(job.models){
    voiceControlPending=true;
    markHandled(job);saveState();
    // Settings controls stay outside the chat queue and transcript.
    let request;
    try { request = JSON.parse(job.text || '{}'); } catch {}
    const action = request?.sign_in === true ? signIn(job, request)
      : request?.connection_check === true ? checkConnection(job, request) : catalog.request(job);
    action.then(async()=>{
      controlAcks.push({session:job.session,id:job.id});if(controlAcks.length>32)controlAcks.shift();
      const result=await publishNow();if(result.written>0&&!result.failures.length)signal('ack',job.id,true);
      if(exitWhenIdle)process.exit(result.failures.length?1:0);
    }).catch(error=>{log('models:',error.message);if(exitWhenIdle)process.exit(1);});return;
  }
  if (job.voice !== undefined) {
    voiceControlPending = true;
    // Player audio controls never reach a model or enter the agent queue.
    markHandled(job); saveState();
    speechAcks.push({session:job.session,id:job.id});if(speechAcks.length>32)speechAcks.shift();
    speech.control(job.voice,job.text,key=>{
      const messages=transcripts.chats[job.chat]?.messages || [];
      return findReply(messages,key);
    }).catch(error=>{log('voice:',error.message);}).then(()=>publishNow()).then(result=>{ if(result.written>0 && !result.failures.length)signal('ack',job.id,true); if(exitWhenIdle)process.exit(result.failures.length ? 1 : 0); });
    return;
  }
  if (job.ctx !== undefined) setContext(job);
  if (job.forget) {
    // A deleted chat: forget it and ack. No agent run.
    markHandled(job);
    forgetChat(job);
    saveState();
    signal('ack', job.id, true);
    return;
  }
  if (job.hello) {
    // The addon announcing itself: ack, offer a restore if its data is fresh,
    // and refresh the slots so it can read our clock. No agent run.
    markHandled(job);
    saveState();
    signal('ack', job.id, true);
    maybeOfferRestore(job);
    // Even an empty set: a client holding layers from a reset bridge must drop them.
    mapShareUntil = Date.now() + MAP_SHARE_MS;
    publishNow(true, true);
    log(`hello from session ${job.session}${pendingRestore ? ' (restore offered)' : ''}`);
    return;
  }
  const key = chatKey(job);
  const cur = running.get(key);
  if (cur && cur.job.id === job.id) return;
  const q = queued.get(key);
  if (q && q.id === job.id) return;
  // Only one unsent request per chat can be on the wire. Do not silently lose
  // a queued instruction if an older addon sends another before its reply.
  if (q) { queued.delete(key); finish(q, 'stopped', 'Replaced by a newer message.'); }
  rememberPending(job);
  if (cur || running.size >= MAX_PARALLEL) {
    queued.set(key, job);
    log(`#${job.id}${job.session ? '@' + job.session : ''} queued (${cur ? 'chat busy' : running.size + ' running'})`);
    return;
  }
  runJob(job);
}

function drainQueue() {
  for (const [key, job] of queued) {
    if (running.size >= MAX_PARALLEL) break;
    if (running.has(key)) continue;
    queued.delete(key);
    runJob(job);
  }
}

function runJob(job) {
  job.startedAt = Date.now();
  const key = chatKey(job);
  const cwd = resolveCwd(job.cwd);
  job.cwd = cwd;
  const tag = `#${job.id}${job.session ? '@' + job.session : ''}`;
  signal('sig', job.id, false);
  resetBeats(job.id);
  signal('ack', job.id, true);
  if (!fs.existsSync(cwd)) {
    log(`${tag} cwd does not exist: ${cwd}`);
    const sibs = siblingFolders();
    finish(job, 'error', `Folder does not exist: ${cwd}\n` +
      `Paths are relative to ${DEFAULT_CWD}.` +
      (sibs.length ? `\nFolders there: ${sibs.join(', ')}` : '') +
      `\nUse /wow-ai cd <folder> to pick one, or /wow-ai cd alone for the default.`);
    return;
  }
  try { A.validateProject(cwd); }
  catch (error) { finish(job, 'error', error.message); return; }
  // Which agent: the chat's own (an "agent=" flag), else the bridge's default.
  const agentId = job.agent ? A.normalizeAgent(job.agent) : DEFAULT_AGENT;
  if (!agentId) {
    log(`${tag} unknown agent "${job.agent}"`);
    finish(job, 'error', `Unknown agent "${job.agent}". This bridge knows: ${A.agentIds().join(', ')}.\n` +
      `Use /wow-ai agent <name> to pick one, or /wow-ai agent alone for the default (${DEFAULT_AGENT}).`);
    return;
  }
  job.agent = agentId;
  const agent = A.AGENTS[agentId];
  let acfg;
  try{acfg=Models.applyOptions(A.agentConfig(cfg,agentId),agentId,job.options,catalog.cache.get(agentId));}
  catch(e){finish(job,'error',e.message);return;}
  const cmd = A.resolveCommand(agentId, acfg);
  if (!cmd.found) {
    log(`${tag} ${agentId} not found: ${cmd.note}`);
    finish(job, 'error', `${agent.name} is not installed on the bridge PC: ${cmd.note}.`);
    return;
  }
  const skey = sessKey(job);
  if (job.newSession) { delete state.sessions[skey]; delete state.sessions[key]; }
  // Agents keep sessions per project folder, and a session belongs to the agent
  // that made it, so a chat that changes either starts fresh.
  const prevCwd = state.sessionCwd && state.sessionCwd[skey];
  if (prevCwd && !sameFolder(prevCwd, cwd) && state.sessions[skey]) {
    log(`${tag} folder changed (${prevCwd} -> ${cwd}): new session`);
    delete state.sessions[skey]; delete state.sessions[key];
  }
  const prevAgent = (state.sessionAgent && state.sessionAgent[skey]) || 'claude';
  if (prevAgent !== agentId && state.sessions[skey]) {
    log(`${tag} agent changed (${prevAgent} -> ${agentId}): new session`);
    delete state.sessions[skey]; delete state.sessions[key];
  }
  const identity=JSON.stringify([agentId,acfg.model||'',acfg.variant||'',acfg.effort||'',acfg.permissionMode||'',acfg.researchOnly===true]);
  if((state.sessionSettings?.[skey] && state.sessionSettings[skey]!==identity) || (job.options && !state.sessionSettings?.[skey])){delete state.sessions[skey];delete state.sessions[key];}
  if (Array.isArray(job.allow) && job.allow.length) {
    if(agentId==='kilo'){finish(job,'error','Kilo cannot use the bridge Allow button. Review its permission configuration outside the game.');return;}
    const added = allowRules(agentId, job.allow);
    log(`${tag} allowed for ${agentId}: ${job.allow.join(', ')}${added.length ? '' : ' (already allowed)'}`);
  }
  maybeOfferRestore(job);
  // Resolve only this stable chat ID before launching any client. The handoff
  // is supplied on every turn, including valid resumed sessions, so a client's
  // own compaction/reset cannot make an empty goals database erase the task.
  if (!Object.hasOwn(job, 'conversationContext')) job.conversationContext = Continuity.forChat(transcripts, job);
  const conversation = job.conversationContext;
  if (!job.userRecorded) { noteMessage(job, 'user', job.text); job.userRecorded = true; }
  const resume = state.sessions[skey] || state.sessions[key];

  // Bind identity to this request, never a different chat's cached hello.
  const ctx = cfg.gameContext === false ? '' : String(job.ctx || '');
  const designing = /\b(themes?|skin|interface|ui|hud|layout|glow|spellbook|fonts?|menus?|bags|design|edit mode)\b/i.test(job.text)
    || job.conversationContext?.recent_messages?.slice(-4).some(m => /Theme revision \d+ published/.test(m.text));
  const themeGuide = Themes.guidance(cfg, designing);
  const system = P.systemPrompt(ctx, primer()) + themeGuide;
  const systemShort = P.systemPrompt(ctx, '') + themeGuide;
  const promptFile = path.join(TMP_DIR, `prompt-${job.id}-${Date.now().toString(36)}.txt`);
  const diagnosticFile = agentId === 'agy' ? promptFile + '.agy.log' : null;
  const input = agent.input({ cwd, prompt: job.text, conversation, system, systemShort, resume, cfg: acfg });
  if (input.promptFile !== undefined) {
    try { fs.mkdirSync(TMP_DIR, { recursive: true }); fs.writeFileSync(promptFile, input.promptFile); }
    catch (e) { finish(job, 'error', `Could not write the prompt file ${promptFile}: ${e.message}`); return; }
  }
  let args,env;
  try {
    args = [...cmd.args, ...agent.args({cfg: acfg, resume, cwd, system, systemShort, input, promptFile,prompt: job.text, conversation, timeoutMs: cfg.timeoutMs})];
    if (diagnosticFile) { fs.mkdirSync(TMP_DIR, {recursive:true}); args.push('--log-file', diagnosticFile); }
    env = agent.env({ ...process.env }, acfg);
  } catch(e) {finish(job,'error',`${agent.name} launch configuration failed: ${e.message}`);return;}
  // Where this run's tools append map commands (docs/MAP.md); any agent can use it.
  try {
    fs.mkdirSync(MAP_DIR, { recursive: true });
    fs.rmSync(mapFileFor(job), { force: true });
    env.WOW_AI_MAP_FILE = mapFileFor(job);
  } catch (e) { log(`${tag} map file unavailable: ${e.message}`); }

  log(`${tag} (${job.via}) ${agent.name} starting in ${cwd}${resume ? ' (resume ' + resume.slice(0, 8) + ')' : ' (new session)'}${ctx ? ' [game context]' : ''}${running.size ? ' [' + (running.size + 1) + ' running]' : ''}`);
  const child = require('./background-process').spawnBackground(cmd.file, args, { cwd, env, windowsHide: true, detached:process.platform !== 'win32', stdio: [input.stdin !== undefined ? 'pipe' : 'ignore', 'pipe', 'pipe'] });
  running.set(key, { job, child });
  publish(key, { chat: job.chat, id: job.id, status: 'working', text: resume ? 'thinking...' : 'starting a new session...', activity:activitySnapshot(job), cwd, session: resume, agent: agentId }, true);
  if (input.stdin !== undefined) { child.stdin.on('error', () => {}); child.stdin.end(input.stdin); }

  const parser = agent.parser();
  const progress = [];
  const journal = new Research.Journal();
  job.journal = journal;
  let sessionId = resume || '';
  let result = null;       // { text, error } once the agent has produced its reply
  const denied = new Set(); // allowlist rules the run was refused (Claude syntax)
  const notes = [];        // bridge remarks appended to the reply
  let stderr = '';
  let buffer = '';
  let stdoutText = '';
  let parserError = false;
  let observedActivity = false;
  let settled = false, terminalQueued = false;

  const progressText = () => progress.map(entry => entry.text).join('\n');
  const pushProgress = (line, stepId) => {
    if (job.cancelled || job.finished || settled) return;
    line = Continuity.extractTask(line).text;
    if (!line) return;
    const entry = stepId === undefined ? null : progress.find(entry => entry.id === stepId);
    if (entry) entry.text = line;
    else progress.push({id: stepId, text: line});
    while (progress.length > 40) progress.shift();
    beat(job);
    publish(key, { chat: job.chat, id: job.id, status: 'working', text: progressText(), activity:activitySnapshot(job), research: journal.wire(), cwd, session: sessionId, agent: agentId }, false);
  };
  if (agent.stream === 'text') pushProgress(`${agent.name} is working (no live progress)`);
  if (input.note) notes.push(input.note);
  // Long thinking stretches produce no tool events; keep the heartbeat alive anyway.
  const keepalive = setInterval(() => {
    if (job.finished || job.cancelled || settled) return;
    beat(job);
    publish(key, { chat:job.chat, id:job.id, status:'working', text:progressText() || 'Waiting for the next agent update.', activity:activitySnapshot(job), research:journal.wire(), cwd, session:sessionId, agent:agentId }, false);
  }, 45000);

  const handleLine = (line) => {
    if (parserError || job.cancelled || job.finished || settled || terminalQueued) return;
    let ev;
    try { ev = JSON.parse(line); } catch { return; }
    if (!ev || typeof ev !== 'object') return;
    noteActivity(job);
    const toolRecorded = journal.feed(ev, agentId);
    if (toolRecorded) {
      observedActivity = true;
      const current = journal.lastUpdated;
      pushProgress(`${current.status === 'running' ? 'Checking' : current.status === 'error' ? 'Failed' : 'Checked'}: ${current.name}`,
        agentId === 'agy' ? current.id : undefined);
    }
    let r;
    try {
      r = parser.feed(ev);
      if (!r || !Array.isArray(r.progress) || !Array.isArray(r.denied) || !Array.isArray(r.notes)) {
        throw new Error('agent parser returned an invalid event result');
      }
    } catch (err) {
      parserError = true;
      const detail = err instanceof Error ? err.message : String(err);
      result = { text: `${agent.name} returned an unreadable event.`, error: true };
      notes.push(`${agent.name} event parser failed: ${detail}`);
      log(`${tag} parser error: ${err && err.stack ? err.stack : detail}`);
      return;
    }
    if (r.session) { sessionId = r.session; observedActivity = true; }
    if (r.progress.length) observedActivity = true;
    if (agentId !== 'agy' || !toolRecorded) {
      const index = ev.step_update?.step_index;
      const stepId = agentId === 'agy' && Number.isSafeInteger(index) ? String(index) : undefined;
      for (const p of r.progress) pushProgress(p, stepId);
    }
    for (const d of r.denied) denied.add(d);
    notes.push(...r.notes);
    if (r.done) {
      result = r.done;
      terminalQueued = true;
      // A valid terminal event is authoritative. MCP grandchildren can retain
      // stdout after the answer is complete; do not wait for pipe closure.
      Promise.resolve().then(() => {
        if (settled || job.finished) return;
        settleRun(result.error ? 1 : 0);
        killTree(child);
      });
    }
  };

  // Decode across chunk boundaries: a UTF-8 character may span two pipe reads.
  child.stdout.setEncoding('utf8');
  child.stderr.setEncoding('utf8');
  child.stdout.on('data', (chunk) => {
    if (settled || terminalQueued || job.finished || job.cancelled) return;
    if (agent.stream === 'text') {
      stdoutText += chunk.toString('utf8');
      // Plain-text adapters cannot prove that work has not started once they
      // produce output. Never replay such a turn on a later session error.
      if (stdoutText.trim()) { observedActivity = true; noteActivity(job); beat(job); }
      return;
    }
    buffer += chunk.toString('utf8');
    let nl;
    while ((nl = buffer.indexOf('\n')) >= 0) {
      const line = buffer.slice(0, nl).trim();
      buffer = buffer.slice(nl + 1);
      if (line) handleLine(line);
    }
  });
  child.stderr.on('data', (chunk) => { stderr = (stderr + chunk).slice(-65536); });

  const timeLimit = cfg.timeoutMs || 1800000;
  const timer = setTimeout(() => {
    if (settled || job.finished) return;
    log(`${tag} timed out after ${timeLimit} ms, killing`);
    settleRun(null, true);
    killTree(child);
  }, timeLimit);

  const cleanup = () => {
    clearTimeout(timer);
    clearInterval(keepalive);
    if (input.promptFile !== undefined) { try { fs.unlinkSync(promptFile); } catch {} }
  };
  const readDiagnostics = () => {
    if (!diagnosticFile) return '';
    let fd;
    try {
      fd=fs.openSync(diagnosticFile,'r');
      const size=fs.fstatSync(fd).size, bytes=Buffer.alloc(Math.min(size,262144));
      fs.readSync(fd,bytes,0,bytes.length,Math.max(0,size-bytes.length));
      return bytes.toString('utf8');
    } catch { return ''; }
    finally { if(fd!==undefined)fs.closeSync(fd);try{fs.unlinkSync(diagnosticFile);}catch{} }
  };

  child.on('error', (err) => {
    if (settled || job.finished) return;
    settled = true;
    cleanup();
    readDiagnostics();
    if (job.cancelled) { finish(job, 'stopped', 'Stopped by you. Send a new message when ready.'); return; }
    finish(job, 'error', `Could not start ${agent.name} (${cmd.file}): ${err.message}\nSet agents.${agentId}.path in config.json.`);
  });

  function settleRun(code, timedOut = false) {
    if (settled) return;
    cleanup();
    const diagnostics = readDiagnostics();
    if (job.cancelled) { finish(job, 'stopped', 'Stopped by you. Send a new message when ready.'); return; }
    if (job.finished) return;
    if (timedOut) {
      const minutes = timeLimit % 60000 === 0;
      const count = timeLimit / (minutes ? 60000 : 1000);
      const unit = minutes ? 'minute' : 'second';
      result = {text: `The bridge timed out after ${count} ${unit}${count === 1 ? '' : 's'} waiting for a final reply from ${agent.name}.`, error: true};
      buffer = '';
    } else if (buffer.trim()) { handleLine(buffer.trim()); buffer = ''; }
    if (!timedOut && typeof parser.finish === 'function') {
      try {
        const r = parser.finish({ stdout: stdoutText, stderr, code, diagnostics });
        if (r && r.session) { sessionId = r.session; observedActivity = true; }
        if (r && r.done) result = r.done;
        if (r && Array.isArray(r.notes)) notes.push(...r.notes);
      } catch (err) {
        result = { text: `${agent.name} output parser failed: ${err.message}`, error: true };
      }
    }
    if (buffer.trim()) handleLine(buffer.trim());
    settled = true;
    if (!timedOut && Continuity.missingSession({resume, retried: job.resumeRecoveryAttempted,
        code, result, stderr: stderr + '\n' + diagnostics, activity: observedActivity})) {
      job.resumeRecoveryAttempted = true;
      delete state.sessions[skey]; delete state.sessions[key];
      saveState();
      if (running.get(key)?.child === child) running.delete(key);
      log(`${tag} saved agent session unavailable; restoring this chat's context into a new session`);
      runJob(job);
      return;
    }
    if (sessionId) {
      state.sessions[skey] = sessionId;
      (state.sessionCwd = state.sessionCwd || {})[skey] = cwd;
      (state.sessionAgent = state.sessionAgent || {})[skey] = agentId;
      (state.sessionSettings = state.sessionSettings || {})[skey] = identity;
    }
    // Map marks count whatever the outcome: the tools already reported them.
    const mapped = takeMapCommands(job, result ? result.text : '');
    if (result) result.text = !timedOut && !result.error && code === 0
      ? Themes.consume(cfg, mapped.text) : mapped.text;
    if (mapped.note) notes.push(mapped.note);
    const extra = notes.length ? `\n\n[bridge] ${notes.join('\n\n[bridge] ')}` : '';
    if (result && !result.error) {
      const body = String(result.text || '').trim() || (notes.length ? '' : `(${agent.name} finished without a reply)`);
      finish(job, 'done', (body + extra).trim(), sessionId, [...denied]);
    } else if (result) {
      finish(job, 'error', (String(result.text || '') + extra).trim(), sessionId, [...denied]);
    } else {
      finish(job, 'error', `${agent.name} exited with code ${code} and no result.\n${stderr.trim().slice(-1500)}`, sessionId);
    }
  }
  child.on('close', code => { if (settled) { readDiagnostics(); return; } settleRun(code); });
}

async function finish(job, status, text, session, denied) {
  if (job.finished) return; // spawn failures fire both 'error' and 'close'
  job.finished = true;
  job.finishStatus = status;
  if (status === 'error' && job.agent === 'claude' && /^Not logged in\b/i.test(text) && A.signInAgents().includes('claude')) {
    text = 'Claude is signed out in the WoWAI profile. Open Chat settings, select Claude, and click Sign in.';
  }
  markHandled(job);
  saveState();
  // A finished reply ends with the "TL;DR:" block the system prompt asks for:
  // that part is what the game chat prints; the window gets the whole reply.
  let summary = '';
  const agentElapsedMs = Math.max(0, Date.now() - (job.startedAt || Date.now()));
  if (job.journal && job.journal.full().length) {
    const archive = path.join(HERE, 'research', `${String(job.chat || 'default').replace(/[^\w-]/g, '_')}-${job.id}.json`);
    try {
      fs.mkdirSync(path.dirname(archive), { recursive: true });
      atomicWrite(archive, JSON.stringify({ chat: job.chat, id: job.id, captured_at: new Date().toISOString(), agent_elapsed_ms:agentElapsedMs, calls: job.journal.full() }, null, 2));
      job.research = job.journal.wire(archive);
    } catch (err) {
      log('research archive failed:', err.message);
      job.research = job.journal.wire();
      job.research.archive_error = 'Archive unavailable; displayed tool results may be previews.';
    }
    job.research.elapsed_ms = agentElapsedMs;
  }
  let macros = [];
  const recovered = Continuity.extractTask(text);
  text = recovered.text;
  if (status === 'done') {
    job.taskCheckpoint = recovered.checkpoint;
    job.speech_key = randomUUID();
    ({ text, summary } = P.splitSummary(text));
    // After the split: a macro block the agent put after "TL;DR:" must not end up
    // in the game-chat summary.
    const m = P.extractMacros(text);
    text = m.text + (m.notes.length ? `\n\n[bridge] ${m.notes.join('; ')}` : '');
    macros = m.macros;
    summary = P.stripMacroBlocks(summary);
  }
  noteMessage(job, status === 'done' ? 'assistant' : 'system', status === 'error' ? 'Bridge error: ' + text : text, macros);
  const delivered = await publish(chatKey(job), { chat: job.chat, id: job.id, status, text, summary, speech_key:job.speech_key, research: job.research, resources: Research.urls(text), cwd: job.cwd, session, denied, macros, agent: job.agent || '' }, true);
  // Keep the durable marker until the final snapshot has actually been written.
  // A crash during publication must also release the old pending UI on restart.
  if (delivered.written > 0 && delivered.failures.length === 0) {
    delete state.pending[`${chatKey(job)}:${job.id}`];
    saveState();
  }
  // The signal and next job must wait for every slot: never signal an older file.
  if (running.get(chatKey(job))?.job === job) running.delete(chatKey(job));
  const deliveryOK = delivered.written > 0 && delivered.failures.length === 0;
  if (deliveryOK) signal('sig', job.id, true);
  if (status==='done' && deliveryOK && !exitWhenIdle && !forgotten.has(job.chat)) {
    try {await speech.completed(text);} catch(err) {log('voice:',err.message);}
  }
  log(`#${job.id}${job.session ? '@' + job.session : ''} ${status} (${text.length} chars${summary ? ', summary ' + summary.length : ', no summary'}; agent ${agentElapsedMs}ms; delivery ${Math.round(delivered.elapsedMs)}ms)`);
  drainQueue();
  if (exitWhenIdle && running.size === 0) process.exit(status === 'done' && deliveryOK ? 0 : 1);
}

// ---------------------------------------------------------------------------
// Input loops
// ---------------------------------------------------------------------------

function pollSavedVariables() {
  let st;
  try { st = fs.statSync(SAVED_VARS); } catch { return; }
  if (st.mtimeMs === lastMtime) return;
  lastMtime = st.mtimeMs;
  const job = readOutbox();
  if (job) submit(job);
}

// Windows: capture.ps1 (GDI). macOS: capture_mac.py (native screencapture). Elsewhere: capture_x11.py (Wine/X11).
function captureCommand() {
  if (process.platform === 'win32') {
    return ['powershell.exe', ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', path.join(HERE, 'capture.ps1'),
      '-Cell', String(cap.cellPx), '-Cells', String(cap.cellsPerRow), '-MaxRows', String(cap.maxRows),
      '-IntervalMs', String(cap.intervalMs), '-ProcessName', cap.processName]];
  }
  if (process.platform === 'darwin') {
    const args = [path.join(HERE, 'capture_mac.py'),
      '--cell', String(cap.cellPx), '--cells', String(cap.cellsPerRow), '--max-rows', String(cap.maxRows),
      '--interval-ms', String(cap.intervalMs), '--process-name', cap.processName];
    if (cap.windowName) args.push('--window-name', cap.windowName);
    return [cap.python || 'python3', args];
  }
  const args = [path.join(HERE, 'capture_x11.py'),
    '--cell', String(cap.cellPx), '--cells', String(cap.cellsPerRow), '--max-rows', String(cap.maxRows),
    '--interval-ms', String(cap.intervalMs), '--process-name', cap.processName];
  if (cap.windowName) args.push('--window-name', cap.windowName);
  if (cap.keepComposited) args.push('--keep-composited');
  return [cap.python || 'python3', args];
}

function startCapture() {
  const [cmd, args] = captureCommand();
  const ps = spawn(cmd, args, { windowsHide: true, stdio: ['ignore', 'pipe', 'pipe'] });
  const rl = readline.createInterface({ input: ps.stdout });
  rl.on('line', (line) => {
    let ev;
    try { ev = JSON.parse(line); } catch { return; }
    if (ev.info) { log('capture:', ev.info); return; }
    if (ev.warn) { log('capture:', ev.warn); return; }
    if (ev.error) { log('capture error:', ev.error); return; }
    if (typeof ev.id === 'number') {
      const jobs = receiveStrip(ev.id, ev.text);
      if (!jobs.length) return;
      log(`strip #${ev.id}: ${jobs.length} message(s)`);
      for (const job of jobs) submit(job);
    }
  });
  ps.stderr.on('data', (d) => log('capture stderr:', String(d).trim().slice(0, 300)));
  ps.on('error', (err) => log(`capture could not start (${cmd}): ${err.message}`));
  ps.on('close', (code) => {
    log(`capture exited (${code}); restarting in 5 s`);
    setTimeout(startCapture, 5000);
  });
}

function agentLine(id) {
  const acfg = A.agentConfig(cfg, id);
  const cmd = A.resolveCommand(id, acfg);
  if (!cmd.found) return `not found - ${cmd.note}`;
  const where = cmd.args.length ? `${cmd.file} ${cmd.args.join(' ')}` : cmd.file;
  const rules = Array.isArray(acfg.allowedTools) ? acfg.allowedTools.length : 0;
  return `${where}  [${acfg.permissionMode || 'acceptEdits'}${id === 'codex' ? '' : ', ' + rules + ' allowed tool rules'}${acfg.model ? ', model ' + acfg.model : ''}]`;
}

function banner() {
  console.log('WoW AI bridge');
  console.log(`  folder   : ${DEFAULT_CWD}  (${DEFAULT_CWD_SOURCE}; chats can override with /wow-ai cd)`);
  console.log(`  addons   : ${cfg.addonDir}`);
  console.log(`  addon    : ${addonInstalled() ? 'installed' : 'NOT INSTALLED - run: node setup.js, then restart WoW'}`);
  console.log(`  slots    : ${slotsInstalled() ? SLOTS + ' installed' : 'NOT INSTALLED - run: node setup.js (or node bridge/install-slots.js), then restart WoW'}`);
  console.log(`  capture  : ${cap.enabled ? 'on (' + cap.processName + ', ' + cap.cellsPerRow + 'x' + cap.maxRows + ' cells of ' + cap.cellPx + 'px)' : 'off'}`);
  console.log(`  parallel : up to ${MAX_PARALLEL} chats at once`);
  console.log(`  fallback : ${SAVED_VARS}`);
  console.log(`  agent    : ${DEFAULT_AGENT} (default; chats pick their own with /wow-ai agent)`);
  for (const id of A.agentIds()) console.log(`  ${id.padEnd(9)}: ${agentLine(id)}`);
  console.log(`  sessions : ${Object.keys(state.sessions).length} saved`);
  const ctx = gameContext();
  console.log(`  context  : ${cfg.gameContext === false ? 'off (gameContext in config.json)' : ctx ? (ctx.split('\n').find(l => /^Character:/i.test(l)) || ctx.split('\n')[0]).slice(0, 100) : 'none yet (the addon sends it with its hello; /wow-ai context in game)'}`);
  console.log(`  primer   : ${!PRIMER_FILE ? 'off (primerFile in config.json)' : primer() ? path.resolve(REPO, PRIMER_FILE) + ' (' + primer().length + ' chars, with the context)' : 'NOT FOUND: ' + path.resolve(REPO, PRIMER_FILE)}`);
  console.log('Leave this window open while you play. Ctrl+C to stop.\n');
}

async function recoverStartup() {
  const interrupted = Object.values(state.pending);
  // The on-disk outbox may predate this bridge or contain a prompt the previous
  // version never marked handled. Normal startup observes it; it never runs it.
  const saved = readOutbox();
  if (!exitWhenIdle && saved?.cancel !== undefined) cancelJobs(saved);
  if (!exitWhenIdle && saved && saved.voice === undefined && !saved.models && saved.cancel === undefined && !alreadyHandled(saved)) interrupted.push(saved);
  for (const job of interrupted) {
    delete state.sessions[sessKey(job)];
    delete state.sessions[chatKey(job)];
    await finish(job, 'stopped', 'The bridge restarted. The previous request was stopped and was not resumed. Send a new message to continue.');
  }
  // Baseline every saved record, including old audio/settings controls. Fresh
  // reload writes after startup are still accepted. --once is explicit replay.
  if (!exitWhenIdle && saved) { markHandled(saved); saveState(); }
}

async function main() {
banner();
await companion.start({directory:HERE,config:cfg,cwd:DEFAULT_CWD,background:!exitWhenIdle});
await recoverStartup();
companionPublishing = true;
if (inject !== null) {
  submit({ id: state.lastId + 1, session: '', chat: '', text: inject, cwd: '', newSession: false, via: 'inject', agent: injectAgent || '' });
} else {
  pollSavedVariables();
  if (once) {
    if (running.size === 0 && !voiceControlPending) { console.log('nothing pending'); process.exit(0); }
  } else {
    setInterval(pollSavedVariables, cfg.pollMs || 750);
    presenceBeat();
    setInterval(presenceBeat, cfg.presenceIntervalMs || 30000);
    if (cap.enabled) startCapture();
  }
}
}
main().catch(err => { console.error(err); process.exit(2); });
