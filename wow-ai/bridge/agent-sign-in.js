'use strict';

const fs = require('fs');
const path = require('path');
const A = require('./agents');
const {spawn} = require('child_process');

const OPEN_CONSOLE = [
  'import subprocess, sys',
  'child = subprocess.Popen(sys.argv[1:], creationflags=subprocess.CREATE_NEW_CONSOLE, close_fds=True)',
  'print("opened", flush=True)',
  'raise SystemExit(child.wait())',
].join('\n');
const openWindows = new Map();

function openSignIn(id, {config, cwd, platform = process.platform, start = spawn, timeout = 8000}) {
  if (!A.signInAgents(platform).includes(id)) return Promise.resolve('Sign in is unavailable for this agent.');
  const name = A.displayName(id);
  const command = A.resolveCommand(id, A.agentConfig(config, id));
  if (!command.found) return Promise.resolve(`${name} CLI is missing. Install it before signing in.`);
  if (openWindows.has(id)) return Promise.resolve(`${name} sign-in is already open on your desktop.`);
  const bundled = path.resolve(__dirname, '../../python/python.exe');
  const python = process.env.GOBLIN_EYE_PYTHON || (fs.existsSync(bundled) ? bundled : 'python');
  const profile = path.join(__dirname, 'agent-profile.js');
  const failure = `Could not open the ${name} sign-in window.`;
  let child;
  try {
    A.validateProject(cwd);
    child = start(python, ['-I', '-c', OPEN_CONSOLE, process.execPath, profile, '--sign-in', id], {
      cwd, windowsHide: true, stdio: ['ignore', 'pipe', 'ignore'],
    });
  } catch {
    return Promise.resolve(failure);
  }
  openWindows.set(id, child);
  return new Promise(resolve => {
    let buffer = '';
    const complete = text => { clearTimeout(timer); resolve(text); };
    const release = () => { if (openWindows.get(id) === child) openWindows.delete(id); };
    const timer = setTimeout(() => {
      try { child.kill(); } catch {}
      release();
      complete(failure);
    }, timeout);
    child.stdout.setEncoding('utf8').on('data', data => {
      buffer = (buffer + data).slice(-80);
      if (/^opened\r?$/m.test(buffer)) complete(`${name} sign-in opened on your desktop. Finish there, then use Check connection or send your message again.`);
    });
    const closed = () => { release(); complete(failure); };
    child.once('error', closed);
    child.once('close', closed);
  });
}

module.exports = {openSignIn};
