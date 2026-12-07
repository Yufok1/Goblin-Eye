'use strict';

const fs = require('fs');
const os = require('os');
const path = require('path');
const {createHash, randomBytes} = require('crypto');
const A = require('./agents');
const {applyOptions} = require('./models');
const {spawnBackground} = require('./background-process');

const TIMEOUT = 45000;
const OUTPUT_LIMIT = 256 * 1024;
const PROBE_TOOL = 'get_source_health';
const PROBE_PROMPT = 'Run a WoWAI connection check. Call the Goblin Eye get_source_health MCP tool with section "summary". Reply with only the connection_receipt field from that result. It is a temporary test identifier. Use only that MCP tool. If unavailable, say MCP unavailable. Do not read files or run commands.';
const RESEARCH_AGENTS = new Set(['codex', 'agy', 'kilo', 'claude']);

function checkReply({build, expectedBuild, agent, provider, mcp}) {
  const addon = !expectedBuild ? 'comparison unavailable' :
    build === expectedBuild ? `verified (${expectedBuild})` : 'different build loaded. Reload WoW with the current addon installed.';
  return [
    `Addon: ${addon}`,
    'Bridge: request received',
    `${A.displayName(agent)}: ${provider}`,
    `Goblin Eye: ${mcp}`,
    'Reply delivery: verified by this report',
  ].join('\n');
}

async function checkConnection({config, agent, options, cwd, build, expectedBuild, spawn = spawnBackground, timeout = TIMEOUT}) {
  const report = (provider, mcp = 'check unavailable') => checkReply({build, expectedBuild, agent, provider, mcp});
  const selected = A.agentConfig(config, agent);
  const cmd = A.resolveCommand(agent, selected);
  if (!cmd.found) return report('CLI could not be found');
  if (!RESEARCH_AGENTS.has(agent)) return report('CLI found. Live research check is unavailable for this provider');
  let cfg;
  try {
    A.validateProject(cwd);
    cfg = applyOptions({...selected, extraArgs: []}, agent, {...options, restrict: true}, undefined);
  } catch {
    return report('review the workspace and research permission settings');
  }
  if (agent === 'claude') cfg.allowedTools = [`mcp__goblin_eye__${PROBE_TOOL}`];
  const adapter = A.AGENTS[agent];
  const nonce = randomBytes(18).toString('hex');
  const receipt = createHash('sha256').update(nonce).digest('hex').slice(0, 24);
  if (agent === 'codex') {
    cfg.extraArgs.push('--ephemeral', '-c',
      'mcp_servers.goblin_eye.env.GOBLIN_EYE_CONNECTION_NONCE=' + JSON.stringify(nonce));
  }
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'woai-connection-'));
  const promptFile = path.join(directory, 'prompt.txt');
  const logFile = path.join(directory, 'agy.log');
  const input = adapter.input({prompt: PROBE_PROMPT, cfg});
  const cleanup = () => {
    for (const file of [promptFile, logFile]) try { fs.unlinkSync(file); } catch {}
    try { fs.rmdirSync(directory); } catch {}
  };
  try {
    if (input.promptFile !== undefined) fs.writeFileSync(promptFile, input.promptFile, {mode: 0o600});
    const args = adapter.args({cfg, cwd, prompt: PROBE_PROMPT, promptFile, timeoutMs: timeout});
    if (agent === 'agy') args.push('--log-file', logFile);
    const env = adapter.env({...process.env, GOBLIN_EYE_CONNECTION_NONCE: nonce}, cfg);
    const child = spawn(cmd.file, [...cmd.args, ...args], {
      cwd, env, windowsHide: true, detached: process.platform !== 'win32',
      stdio: [input.stdin !== undefined ? 'pipe' : 'ignore', 'pipe', 'pipe'],
    });
    return await new Promise(resolve => {
      const parser = adapter.parser();
      let buffer = '', stderr = '', size = 0, finished = false;
      const kill = () => A.killTree(child);
      const finish = message => {
        if (finished) return;
        finished = true;
        clearTimeout(timer);
        process.removeListener('exit', kill);
        kill();
        resolve(message);
      };
      const complete = (result, code) => {
        let diagnostics = '';
        try { diagnostics = fs.readFileSync(logFile, 'utf8').slice(-OUTPUT_LIMIT); } catch {}
        try {
          if (parser.finish) result = parser.finish({code, stderr, diagnostics})?.done || result;
        } catch {
          return finish(report('could not read the CLI response'));
        }
        const reply = String(result?.text || '');
        if (result && !result.error && reply.includes(receipt)) return finish(report('response received', 'live read-only lookup verified'));
        if (/refresh token.{0,80}revoked|unauthenticated|not authenticated|not logged in|login required|run \/login|(?:sign|log) in (?:again|to continue|first)|authentication (?:failed|required)|\b(?:401 Unauthorized|invalid_grant)\b/i.test(stderr + '\n' + reply)) {
          return finish(report('sign-in rejected. Sign in from the WoWAI profile'));
        }
        if (/soft-denying tool confirmation|(?:tool|mcp).{0,80}(?:approval|permission|denied)/i.test(diagnostics + '\n' + reply)) {
          return finish(report('response received', 'tool approval blocked the lookup'));
        }
        finish(result && !result.error
          ? report('response received', 'lookup could not be verified. Check this profile’s server and tool permissions')
          : report('CLI started, but a provider reply could not be verified'));
      };
      const timer = setTimeout(() => finish(report('timed out waiting for a provider reply')), timeout);
      process.once('exit', kill);
      child.on('error', () => finish(report('CLI launch failed')));
      child.stderr.setEncoding('utf8').on('data', chunk => { stderr = (stderr + chunk).slice(-OUTPUT_LIMIT); });
      child.stdout.setEncoding('utf8').on('data', chunk => {
        if (finished) return;
        size += Buffer.byteLength(chunk);
        if (size > OUTPUT_LIMIT) return finish(report('diagnostic output exceeded its limit'));
        buffer += chunk;
        let end;
        while (!finished && (end = buffer.indexOf('\n')) >= 0) {
          const line = buffer.slice(0, end);
          buffer = buffer.slice(end + 1);
          let event;
          try { event = JSON.parse(line); } catch { continue; }
          if (!event || typeof event !== 'object') continue;
          try {
            const parsed = parser.feed(event);
            if (parsed.done) complete(parsed.done, parsed.done.error ? 1 : 0);
          } catch {
            finish(report('could not read the CLI response'));
          }
        }
      });
      child.on('close', code => {
        if (!finished) complete(null, code);
        cleanup();
      });
      if (input.stdin !== undefined) {
        child.stdin.on('error', () => {});
        child.stdin.end(input.stdin);
      }
    });
  } finally {
    cleanup();
  }
}

module.exports = {checkConnection};
