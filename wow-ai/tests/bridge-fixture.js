'use strict';
const fs = require('fs');
const os = require('os');
const path = require('path');
const {execFileSync, spawnSync} = require('child_process');

function fixtureRuntime(directory) {
  const storage = path.join(directory, 'runtime');
  fs.mkdirSync(storage);
  fs.writeFileSync(path.join(storage, 'private-access-v1'), '1\n');
  fs.writeFileSync(path.join(storage, 'profile-import-v1.json'), '{"version":1,"copied":[]}');
  return {...process.env, GOBLIN_EYE_STORAGE_ROOT: storage};
}

function bridgeFixture({slots = 2} = {}) {
  const packageDir = fs.mkdtempSync(path.join(os.tmpdir(), 'goblin-test-package-'));
  const root = path.join(packageDir, 'bridge');
  const source = path.join(__dirname, '../bridge');
  fs.mkdirSync(root);
  for (const file of ['bridge.js', 'models.js', 'protocol.js', 'continuity.js', 'agents.js', 'runtime-storage.js',
    'storage-permissions.py', 'hidden-child-process.js', 'hidden-console.py', 'background-process.js',
    'companion-client.js', 'companion-worker.js', 'research.js', 'evidence.js', 'publisher.js', 'activity.js',
    'instance-lock.js', 'kilo-policy.js', 'speech.js', 'speak.ps1', 'install-slots.js', 'connection-check.js', 'theme-studio.js', 'theme-schema.js', 'theme-saved.js', 'fs-retry.js']) {
    fs.copyFileSync(path.join(source, file), path.join(root, file));
  }
  fs.copyFileSync(path.join(source, '../../runtime-storage.json'), path.join(packageDir, 'runtime-storage.json'));
  const build = path.join(packageDir, 'addon/WoWAI/WoWAI.lua');
  fs.mkdirSync(path.dirname(build), {recursive: true});
  fs.copyFileSync(path.join(source, '../addon/WoWAI/WoWAI.lua'), build);
  const cfg = {defaultCwd: root, addonDir: path.join(root, 'addons'), inboxFile: path.join(root, 'addons/WoWAI/Inbox.lua'),
    savedVariablesFile: path.join(root, 'save.lua'), capture: {enabled: false}, slots, actMax: slots, presenceMax: slots};
  fs.mkdirSync(path.dirname(cfg.inboxFile), {recursive: true});
  fs.writeFileSync(path.join(path.dirname(cfg.inboxFile), 'WoWAI.toc'), '## Interface: 16001');
  const configFile = path.join(root, 'config.json');
  fs.writeFileSync(configFile, JSON.stringify(cfg));
  const env = fixtureRuntime(root);
  execFileSync(process.execPath, [path.join(root, 'install-slots.js')], {env});
  const run = (...args) => spawnSync(process.execPath, [path.join(root, 'bridge.js'), ...args], {
    cwd: root, env, encoding: 'utf8', timeout: 25000,
  });
  return {root, cfg, configFile, run};
}
module.exports = {bridgeFixture, fixtureRuntime};
