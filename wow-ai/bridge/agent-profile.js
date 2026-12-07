#!/usr/bin/env node
'use strict';
// User-invoked interactive login/settings use the same private home as chat.
function main(argv, {activate = require('./runtime-storage').activate,
  agents = require('./agents'), spawnSync = require('child_process').spawnSync,
  config = () => require('./config.json')} = {}) {
  const signIn = argv[0] === '--sign-in';
  const env = activate(), id = agents.normalizeAgent(argv[signIn ? 1 : 0]);
  if (!id) throw Error('Usage: node wow-ai/bridge/agent-profile.js <agent> [CLI arguments]');
  agents.validateProject(process.cwd());
  const args = signIn ? agents.signInArgs(id) : argv.slice(1);
  if (!args) throw Error('WoWAI sign-in is unavailable for this agent.');
  const command = agents.resolveCommand(id, signIn ? agents.agentConfig(config(), id) : {});
  if (!command.found) throw Error(agents.displayName(id) + ' is not installed.');
  if (signIn) console.log(`Sign in to ${agents.displayName(id)} for WoWAI. Return to WoWAI after completing the provider's prompts.\n`);
  const result = spawnSync(command.file, [...command.args, ...args], {env, cwd: process.cwd(), windowsHide: true, stdio: 'inherit'});
  if (result.error) throw result.error;
  return result.status ?? 1;
}
module.exports = {main};
if (require.main === module) {
  const argv = process.argv.slice(2);
  try {process.exitCode = main(argv);}
  catch (error) {console.error(error.message); process.exitCode = 1;}
  if (argv[0] === '--sign-in' && process.exitCode && process.stdin.isTTY) {
    const terminal = require('readline').createInterface({input: process.stdin, output: process.stdout});
    terminal.question('Press Enter to close this window. ', () => terminal.close());
  }
}
