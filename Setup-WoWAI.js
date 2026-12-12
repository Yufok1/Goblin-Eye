#!/usr/bin/env node
'use strict';
// Local setup only. Never logs in, changes global agent config or controls WoW.
const fs=require('fs'),path=require('path'),{spawnSync}=require('child_process');
const readline=require('readline/promises');
const A=require('./wow-ai/bridge/agents');
const Storage=require('./wow-ai/bridge/runtime-storage');
const ROOT=__dirname;
const AGY_CONFIG='.agents/mcp_config.json';
function options(argv) {
 const out={};
 for(let i=0;i<argv.length;i++) {
  const key=argv[i].replace(/^--/,'');
  if(!['wow','account','agent','yes','themes','help'].includes(key)||!argv[i].startsWith('--'))throw Error('Unknown option: '+argv[i]);
  if(['yes','themes','help'].includes(key))out[key]=true;
  else {if(!argv[i+1]||argv[i+1].startsWith('--'))throw Error('Missing value for --'+key);out[key]=argv[++i];}
 }
 return out;
}
function isClient(dir) {
 try{return fs.statSync(path.join(dir,'Interface')).isDirectory()&&fs.readdirSync(dir).some(n=>/^Wow.*\.exe$/i.test(n));}catch{return false;}
}
function clients() {
 const roots=[process.env['ProgramFiles(x86)'],process.env.ProgramFiles,'C:/Games','D:','E:','D:/Games','E:/Games'].filter(Boolean);
 return [...new Set(roots.flatMap(r=>['_classic_beta_','_forever_'].map(f=>path.resolve(r+(r.endsWith(':')?'/':''),'World of Warcraft',f))).filter(isClient))];
}
function accounts(client) {
 const base=path.join(client,'WTF','Account');
 try{return fs.readdirSync(base,{withFileTypes:true}).filter(d=>d.isDirectory()&&d.name!=='SavedVariables').map(d=>d.name).sort();}catch{return [];}
}
function atomic(file,data) {
 fs.mkdirSync(path.dirname(file),{recursive:true});
 const tmp=file+'.'+process.pid+'.tmp';
 fs.writeFileSync(tmp,data,{flag:'wx'});
 try {fs.renameSync(tmp,file);}
 finally {if(fs.existsSync(tmp))fs.unlinkSync(tmp);}
}
function json(file,data){atomic(file,JSON.stringify(data,null,2)+'\n');}
function mcpConfigs(root, runtimeRoot=path.join(root,'data','runtime')) {
 const python=path.join(root,'python','python.exe');
 const args=['-m','goblin_eye','--config',path.join(root,'config.json'),'mcp'];
 const portable=Storage.environment({}, {root:runtimeRoot,packageRoot:root,create:false});
 const env={PYTHONPATH:path.join(root,'src')};
 for(const [key,value] of Object.entries(portable))if(!key.startsWith('GOBLIN_EYE_HOST_'))env[key]=value;
 return {
  '.mcp.json':JSON.stringify({mcpServers:{goblin_eye:{command:python,args,env}}},null,2)+'\n',
  [AGY_CONFIG]:JSON.stringify({mcpServers:{'goblin-eye':{command:python,args,env}}},null,2)+'\n',
  'kilo.json':JSON.stringify({mcp:{'goblin-eye':{type:'local',command:[python,...args],environment:env,enabled:true,timeout:30000}}},null,2)+'\n',
  '.codex/config.toml':'# Generated local read-only Goblin Eye MCP connection.\n[mcp_servers.goblin_eye]\ncommand = '+JSON.stringify(python)+'\nargs = '+JSON.stringify(args)+'\n\n[mcp_servers.goblin_eye.env]\n'+Object.entries(env).map(([key,value])=>key+' = '+JSON.stringify(value)+'\n').join(''),
  '.claude/settings.local.json':JSON.stringify({enabledMcpjsonServers:['goblin_eye']},null,2)+'\n'
 };
}
function readConfig(text) {
 const value=JSON.parse(text.replace(/^\uFEFF/, '').trim() || '{}');
 if(!value || typeof value!=='object' || Array.isArray(value))throw Error('Expected a JSON object.');
 return value;
}
function mergeConfig(name, existing, generated) {
 if (name === '.codex/config.toml') {
  // Remove just the managed server's tables. Keep unrelated tables, comments,
  // project settings and optional entries such as disabled inherited servers.
  const lines = existing.match(/[^\r\n]*(?:\r\n|\n|\r|$)/g) || [];
  let managed = false;
  const preserved = lines.filter(line => {
   const section = line.match(/^\s*\[\[?\s*([^\]]+)\]\]?\s*(?:#.*)?$/);
   if (section) managed = /^mcp_servers\s*\.\s*(?:goblin_eye|"goblin_eye"|'goblin_eye')\s*(?:\.|$)/.test(section[1]);
   return (!managed || line.trimStart().startsWith('#')) &&
    line.trim() !== '# Generated local read-only Goblin Eye MCP connection.';
  }).join('').trimEnd();
  return (preserved ? preserved + '\n\n' : '') + generated;
 }
 const current = readConfig(existing);
 const next = JSON.parse(generated);
 if (name === '.claude/settings.local.json') {
  return JSON.stringify({...current, enabledMcpjsonServers: [...new Set([
   ...(current.enabledMcpjsonServers || []), ...next.enabledMcpjsonServers,
  ])]}, null, 2) + '\n';
 }
 const field = name === 'kilo.json' ? 'mcp' : 'mcpServers';
 return JSON.stringify({...current, [field]: {...current[field], ...next[field]}}, null, 2) + '\n';
}
function verifyCodexMerge(root, previous, next) {
 const python=path.join(root,'python','python.exe');
 if(!fs.existsSync(python))return;
 const result=spawnSync(python,['-I','-c',`
import json, sys, tomllib
previous, updated = (tomllib.loads(text) for text in json.load(sys.stdin.buffer))
for config in (previous, updated):
    server = config.get('mcp_servers', {})
    server.pop('goblin_eye', None)
    if not server:
        config.pop('mcp_servers', None)
sys.exit(0 if previous == updated else 1)
`],{input:JSON.stringify([previous,next]),encoding:'utf8',windowsHide:true,timeout:10000});
 if(result.status!==0)throw Error('The existing TOML could not be merged while preserving its settings.');
}
function privateAgyConfig(runtimeRoot, generated, selected) {
 const file=path.join(runtimeRoot,'home','.gemini','config','mcp_config.json');
 const existing=fs.existsSync(file)?fs.readFileSync(file,'utf8'):'';
 const server=readConfig(existing).mcpServers?.['goblin-eye'];
 // An existing private connection can take precedence over a workspace entry.
 // Repair only a connection created for this app's read-only MCP executable.
 if(server && (server.args?.length!==5 || server.args[0]!=='-m' || server.args[1]!=='goblin_eye' ||
    server.args[2]!=='--config' || server.args[4]!=='mcp'))return null;
 if(!server && !selected)return null;
 return [file,mergeConfig(AGY_CONFIG,existing,generated)];
}
function install(root,client,account,agent,{runtimeRoot=path.join(root,'data','runtime'),themes=false}={}) {
 Storage.validateRoot(path.resolve(root));
 Storage.validateRoot(path.resolve(client));
 if(!isClient(client))throw Error('Select the client folder containing Wow*.exe and Interface (for example _forever_).');
 if(!accounts(client).includes(account))throw Error('Select an existing account folder. Log into WoW once if none exists.');
 if(!A.normalizeAgent(agent))throw Error('Unknown agent: '+agent);
 const bridge=path.join(root,'wow-ai','bridge'),configFile=path.join(bridge,'config.json');
 const old=fs.existsSync(configFile)?JSON.parse(fs.readFileSync(configFile,'utf8')):null;
 const cfg=old||JSON.parse(fs.readFileSync(path.join(bridge,'config.example.json'),'utf8'));
 if(old&&fs.existsSync(path.join(bridge,'bridge.lock')))throw Error('Stop the chat bridge before running setup again.');
 const project=path.join(root,'Goblin-Eye-Chat');
 if(old?.defaultCwd&&old.defaultCwd!==project)cfg.cwdAliases={...(cfg.cwdAliases||{}),[old.defaultCwd]:project};
 cfg.defaultCwd=project;cfg.addonDir=path.join(client,'Interface','AddOns');
 cfg.inboxFile=path.join(cfg.addonDir,'WoWAI','Inbox.lua');
 cfg.savedVariablesFile=path.join(client,'WTF','Account',account,'SavedVariables','WoWAI.lua');
 cfg.capture.processName=fs.readdirSync(client).find(n=>/^Wow.*\.exe$/i.test(n)).replace(/\.exe$/i,'');
 cfg.agent=agent;cfg.primerFile??='../Goblin-Eye-Chat/AGENTS.md';
 // Existing user preferences remain local; new installs use conservative modes.
 const example=JSON.parse(fs.readFileSync(path.join(bridge,'config.example.json'),'utf8'));
 for(const [id,block] of Object.entries(example.agents))cfg.agents[id]??=block;
 const generated=mcpConfigs(root,runtimeRoot);
 const connections=Object.entries(generated).map(([name,content])=>{
  const target=path.join(project,name);
  try {
   if(!fs.existsSync(target))return [name,target,content];
   const existing=fs.readFileSync(target,'utf8');
   const merged=mergeConfig(name,existing,content);
   if(name==='.codex/config.toml')verifyCodexMerge(root,existing,merged);
   return [name,target,merged];
  } catch(error) {throw Error(`Cannot update ${name}: ${error.message}`);}
 });
 const privateAgy=privateAgyConfig(runtimeRoot,generated[AGY_CONFIG],agent==='agy');
 const backup=path.join(root,'wow-ai','backups','setup-'+Date.now());
 function backupFile(file,relative) {
  if(fs.existsSync(file)){const dest=path.join(backup,relative);fs.mkdirSync(path.dirname(dest),{recursive:true});fs.cpSync(file,dest,{recursive:true});}
 }
 backupFile(configFile,'config.json');
 const addon=path.join(cfg.addonDir,'WoWAI');fs.mkdirSync(addon,{recursive:true});
 for(const file of fs.readdirSync(path.join(root,'wow-ai','addon','WoWAI'))) {
  const target=path.join(addon,file);
  if(file==='Inbox.lua'&&fs.existsSync(target))continue;
  backupFile(target,'addon/'+file);fs.cpSync(path.join(root,'wow-ai','addon','WoWAI',file),target,{recursive:true});
 }
 if(themes || fs.existsSync(path.join(cfg.addonDir,'GoblinEyeThemes','GoblinEyeThemes.toc'))) {
  require('./wow-ai/bridge/theme-install').installThemes(root,cfg.addonDir);
 }
 for(const [name,target,content] of connections) {
  backupFile(target,'chat/'+name);
  atomic(target,content);
 }
 if(privateAgy)atomic(...privateAgy);
 json(configFile,cfg);
 const slots=spawnSync(process.execPath,[path.join(bridge,'install-slots.js')],{encoding:'utf8',windowsHide:true});
 if(slots.status!==0)throw Error('Slot setup failed: '+slots.stderr);
 return {client,account,agent,project,configFile,slots:slots.stdout.trim()};
}
async function main(argv) {
 const env=Storage.activate();
 const opt=options(argv);
 if(opt.help){console.log('Setup-WoWAI.cmd [--wow "<client folder>"] [--account "<folder name>"] [--agent kilo|codex|claude|grok|agy|hermes] [--yes] [--themes]\nRun interactively to select your client, account and agent. No npm install is needed.');return;}
 if(process.platform!=='win32')throw Error('The packaged setup supports Windows.');
 const [major,minor]=process.versions.node.split('.').map(Number);
 if(major<22||(major===22&&minor<2))throw Error('Install Node.js 22.2 or newer for optional in-game chat.');
 let ui;const ask=async(q,fallback='')=>{if(opt.yes)return fallback;ui??=readline.createInterface({input:process.stdin,output:process.stdout});return (await ui.question(q)).trim()||fallback;};
 try {
  let client=opt.wow;
  if(!client){const found=clients();if(found.length===1)client=await ask('WoW client folder ['+found[0]+']: ',found[0]);else client=await ask('WoW client folder (contains Wow*.exe and Interface): ');}
  if(!client||!isClient(client))throw Error('WoW folder was not found. Run setup with --wow "<client folder>".');client=path.resolve(client);
  const names=accounts(client);console.log('Account folders: '+names.join(', '));
  const account=opt.account||await ask('Account folder'+(names.length===1?' ['+names[0]+']':'')+': ',names.length===1?names[0]:'');
  if(!names.includes(account))throw Error('Choose an account explicitly with --account when several exist.');
  const available=['kilo','codex','claude','grok','agy','hermes'].filter(id=>A.resolveCommand(id,{}).found);
  console.log('Installed agent CLIs: '+(available.join(', ')||'none detected; install and log into one before chatting.'));
  const bridgeConfig=path.join(ROOT,'wow-ai','bridge','config.json');
  const previous=fs.existsSync(bridgeConfig)?readConfig(fs.readFileSync(bridgeConfig,'utf8')).agent:null;
  const fallbackAgent=A.normalizeAgent(previous)||available[0]||'codex';
  const agent=opt.agent||await ask('Default agent ['+fallbackAgent+']: ',fallbackAgent);
  const initialize=spawnSync('powershell.exe',['-NoLogo','-NoProfile','-ExecutionPolicy','Bypass','-File',path.join(ROOT,'Run-Goblin-Eye.ps1'),'-InitializeOnly'],{encoding:'utf8',windowsHide:true});
  if(initialize.status!==0)throw Error('Goblin Eye initialization failed: '+initialize.stdout+initialize.stderr);
 const result=install(ROOT,client,account,agent,{runtimeRoot:env.GOBLIN_EYE_STORAGE_ROOT,themes:!!opt.themes});console.log(result.slots);
  console.log('Installed. Start WoW with WoW AI and its reply slots enabled, then run Start-Goblin-Eye-Chat.cmd. Open /wow-ai settings and use Check connection to verify the selected agent. Keep Start-Goblin-Eye.cmd running to import new saves.');
 }finally{ui?.close();}
}
module.exports={options,isClient,accounts,mcpConfigs,install,main};
if(require.main===module)main(process.argv.slice(2)).catch(e=>{console.error('Setup failed: '+e.message);process.exitCode=1;});
