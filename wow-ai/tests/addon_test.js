// Runs the real addon Lua (Codec.lua + WoWAI.lua) in a Lua VM with a stub
// WoW API (wow_stub.lua) and drives it through a session: login, hello, a sent
// message read back off the pixel strip, a reply delivered through a slot, the
// bridge's default folder and agent, a chat that picks another agent, a
// permission denial with Allow, and a restore.
'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('fs');
const path = require('path');
const fengari = require('fengari');
const { lua, lauxlib, lualib, to_luastring, to_jsstring } = fengari;

const ADDON = path.join(__dirname, '..', 'addon', 'WoWAI');
const CELLS_PER_ROW = 200;

function newVM() {
  const L = lauxlib.luaL_newstate();
  lualib.luaL_openlibs(L);
  const run = (code, arg) => {
    if (lauxlib.luaL_loadstring(L, to_luastring(code)) !== lua.LUA_OK) throw new Error('Lua load: ' + to_jsstring(lua.lua_tostring(L, -1)));
    let nargs = 0;
    if (arg !== undefined) { lua.lua_pushstring(L, to_luastring(arg)); nargs = 1; }
    if (lua.lua_pcall(L, nargs, 0, 0) !== lua.LUA_OK) throw new Error('Lua error: ' + to_jsstring(lua.lua_tostring(L, -1)));
  };
  // Evaluate an expression and bring it back as a string (or nil).
  const evaluate = (expr) => {
    run(`local v = (${expr}); if v == nil then RESULT = nil else RESULT = tostring(v) end`);
    lua.lua_getglobal(L, to_luastring('RESULT'));
    const isNil = lua.lua_isnil(L, -1);
    const s = isNil ? null : to_jsstring(lua.lua_tolstring(L, -1));
    lua.lua_pop(L, 1);
    return s;
  };
  const num = (expr) => Number(evaluate(expr));
  run(fs.readFileSync(path.join(__dirname, 'wow_stub.lua'), 'utf8'));
  for (const f of ['Codec.lua', 'Inbox.lua', 'WoWAI.lua', 'Research.lua']) run(fs.readFileSync(path.join(ADDON, f), 'utf8'), 'WoWAI');
  return { run, evaluate, num };
}

// Read the strip the addon drew, exactly like capture.ps1: 3 bits per cell,
// [C7 1A] [id] [len] [payload] [fletcher]. Returns { id, text } or null.
function decodeStrip(vm) {
  if (vm.evaluate('WoWAIStrip and WoWAIStrip.shown') !== 'true') return null;
  vm.run(`
    local parts = {}
    for _, t in ipairs(WoWAIStrip.textures) do
      if t.shown and t.color then
        local c, r = math.floor(t.x / 4), math.floor(-t.y / 4)
        local v = (t.color[1] >= 0.5 and 4 or 0) + (t.color[2] >= 0.5 and 2 or 0) + (t.color[3] >= 0.5 and 1 or 0)
        parts[#parts + 1] = (r * ${CELLS_PER_ROW} + c) .. ":" .. v
      end
    end
    RESULT = table.concat(parts, ",")`);
  const cells = [];
  for (const p of vm.evaluate('RESULT').split(',')) { const [i, v] = p.split(':').map(Number); cells[i] = v; }
  const bytes = [];
  let acc = 0, nbits = 0;
  for (let i = 0; i < cells.length; i++) {
    acc = (acc << 3) | (cells[i] || 0); nbits += 3;
    while (nbits >= 8) { bytes.push((acc >> (nbits - 8)) & 0xff); nbits -= 8; acc &= (1 << nbits) - 1; }
  }
  assert.equal(bytes[0], 0xc7); assert.equal(bytes[1], 0x1a);
  const id = bytes[2] * 256 + bytes[3];
  const len = bytes[4] * 256 + bytes[5];
  let s1 = 0, s2 = 0;
  for (let k = 2; k < 6 + len; k++) { s1 = (s1 + bytes[k]) % 255; s2 = (s2 + s1) % 255; }
  assert.equal(bytes[6 + len], s1, 'fletcher s1'); assert.equal(bytes[7 + len], s2, 'fletcher s2');
  return { id, text: Buffer.from(bytes.slice(6, 6 + len)).toString('utf8') };
}

function stripRecords(vm) {
  const frame = decodeStrip(vm);
  if (!frame) return [];
  return frame.text.split('\x1E').map(r => {
    const p = r.split('\x1F');
    const withCtx = p[4].split(';').includes('c'); // a "c" flag means field 7 is the game context
    const rec = { session: p[0], chat: p[1], id: Number(p[2]), cwd: p[3], flags: p[4], name: p[5], text: p.slice(withCtx ? 7 : 6).join('\x1F') };
    if (withCtx) rec.ctx = p[6];
    return rec;
  });
}

// Make the next LoadAddOn deliver this slot data (a Lua table literal body).
function nextSlot(vm, luaBody) {
  vm.run(`STUB.onLoadAddOn = function(name) WoWAI_SlotData = ${luaBody} end`);
}

function login(vm) {
  vm.run('STUB.FireEvent("ADDON_LOADED", "WoWAI")');
  vm.run('STUB.FireEvent("PLAYER_LOGIN")');
}

// Let the bridge answer the login hello: its slot carries a fresh clock, which is
// what makes the addon consider itself connected (Send is gated on that).
function connect(vm) {
  vm.run('STUB.RunTimers()'); // C_Timer.After(3, SayHello)
  nextSlot(vm, '{ now = time(), cwd = "", replies = {} }');
  vm.run('STUB.now = STUB.now + 6; STUB.Tick()'); // hello poll 5 s later
  assert.equal(vm.evaluate('WoWAI.IsConnected()'), 'true', 'connected after the hello slot');
}

test('one 3508-character paste survives real Lua strip rotation, retries and cancellation', () => {
  const P = require('../bridge/protocol');
  const vm = newVM(); login(vm); connect(vm);
  const text = 'Diagnostic ~f ~~\n'.padEnd(3505, 'x') + 'END';
  vm.run('WoWAIInput:SetText(...); WoWAI.SendFromInput()', text);
  const id = vm.num('WoWAIDB.chats[1].pendingId');
  const first = decodeStrip(vm);
  assert.match(first.text, /^!WA1:/);
  vm.run('STUB.RunTimers()');
  const second = decodeStrip(vm);
  const receive = P.createStripReceiver();
  for (const frame of [second, second]) {
    assert.deepEqual(P.jobsFromStrip(frame.id, frame.text), []); // older bridge
    assert.deepEqual(receive(frame.id, frame.text), []);
  }
  vm.run('STUB.RunTimers()');
  assert.deepEqual(decodeStrip(vm), first);
  const jobs = receive(first.id, first.text);
  assert.equal(jobs.length, 1);
  assert.equal(jobs[0].id, id);
  assert.equal(jobs[0].text, text);
  assert.equal(jobs[0].chat, vm.evaluate('WoWAIDB.chats[1].id'));
  assert.equal(Buffer.from(vm.evaluate('WoWAIDB.outbox.text'), 'hex').toString(), text);
  assert.deepEqual(receive(first.id, first.text), []);
  assert.deepEqual(receive(second.id, second.text), []);
  vm.run('WoWAI.Stop(); STUB.RunTimers()');
  assert.ok(stripRecords(vm).some(r => r.flags === 'cancel=' + id));
});

test('resizing the game window refits the strip to one physical pixel per unit', () => {
  const vm = newVM(); login(vm); connect(vm);
  vm.run('WoWAIInput:SetText("after a resize"); WoWAI.SendFromInput()');
  assert.equal(vm.evaluate('WoWAIStrip.scale == 768 / 1080'), 'true');
  vm.run('function GetPhysicalScreenSize() return 2560, 1440 end; STUB.FireEvent("DISPLAY_SIZE_CHANGED")');
  assert.equal(vm.evaluate('WoWAIStrip.scale == 768 / 1440'), 'true', 'event refits the strip in place');
  assert.match(decodeStrip(vm).text, /after a resize/);
  // Missed event: the next drawn strip still picks up the new size.
  vm.run('function GetPhysicalScreenSize() return 1600, 900 end; WoWAI.Stop()');
  assert.equal(vm.evaluate('WoWAIStrip.scale == 768 / 900'), 'true', 'each draw refits the strip');
});

test('large UTF-8 records arrive intact or are rejected as a whole', () => {
  const P = require('../bridge/protocol');
  const vm = newVM();
  const fragment = text => {
    vm.run('FRAMES=table.concat(WoWAI_Codec.Fragment(65543, ...), string.char(30))', text);
    return vm.evaluate('FRAMES').split('\x1e');
  };
  const prefix = ['session', 'c1', 65543, '', 'n;agent=kilo;c', 'title', 'sender', ''].join('\x1f');
  const prompt = '🌏'.repeat(65535) + 'DONE';
  const frames = fragment(prefix + prompt);
  assert.ok(frames.length > 80);
  assert.ok(frames.every(f => Buffer.byteLength(f) <= 3200 && !f.includes('\ufffd')));
  const receive = P.createStripReceiver();
  const jobs = frames.reverse().flatMap(f => receive(7, f));
  assert.equal(jobs.length, 1);
  assert.equal(jobs[0].text, prompt);
  assert.equal(jobs[0].ctx, 'sender');
  assert.equal(jobs[0].newSession, true);
  assert.equal(jobs[0].agent, 'kilo');
  const corrupt = P.createStripReceiver();
  assert.deepEqual(frames.flatMap(f => corrupt(7, f.replace('DONE', 'FAIL'))), []);
  const [a,b] = fragment(prefix + 'x'.repeat(5000));
  assert.deepEqual(receive(7, a, 0), []);
  assert.deepEqual(receive(7, b, 301000), []); // expired
  assert.deepEqual(receive(8, a, 301001), []); // wrong frame ID
  assert.equal(receive(7, a, 301002).length, 1);
});

test('an oversized draft survives Send without consuming an id', () => {
  const vm = newVM(); login(vm); connect(vm);
  const seq = vm.num('WoWAIDB.lastSeq');
  vm.run('WoWAIInput:SetText(string.rep("x", 262145)); WoWAI.SendFromInput()');
  assert.equal(vm.num('#WoWAIInput:GetText()'), 262145);
  assert.equal(vm.num('WoWAIDB.lastSeq'), seq);
  assert.equal(vm.evaluate('WoWAIDB.chats[1].pendingId'), null);
});

test('Stop emits a cancellation control, preserves drafts and ignores the old reply', () => {
  const vm = newVM(); login(vm); connect(vm);
  const button = () => vm.evaluate('(function() for _,f in ipairs(STUB.frames) do if f.text=="Stop" then return f.enabled end end end)()');
  assert.equal(button(), 'false');
  vm.run('WoWAI.Send("old request"); WoWAIInput:SetText("my next question")');
  const oldId = vm.num('WoWAIDB.chats[1].pendingId');
  const chat = vm.evaluate('WoWAIDB.chats[1].id');
  assert.equal(button(), 'true');
  vm.run('for _,f in ipairs(STUB.frames) do if f.text=="Stop" then f.scripts.OnClick(f);break end end');
  const control = stripRecords(vm).find(r => r.flags === 'cancel=' + oldId);
  assert.ok(control); assert.equal(control.text, '');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].pendingId'), null);
  assert.equal(vm.evaluate('WoWAIInput.text'), 'my next question');
  assert.equal(button(), 'false');
  vm.run('WoWAI.SendFromInput()');
  const newId = vm.num('WoWAIDB.chats[1].pendingId');
  assert.ok(newId > control.id);
  assert.ok(stripRecords(vm).find(r => r.id === newId).flags.split(';').includes('n'));
  nextSlot(vm, `{ now=time(), replies={{chat="${chat}",id=${oldId},status="done",text="STALE REPLY"}}, control_acks={{session="${control.session}",id=${control.id}}} }`);
  vm.run('STUB.now=STUB.now+3; STUB.Tick()');
  assert.equal(vm.num('WoWAIDB.chats[1].pendingId'), newId);
  assert.equal(vm.evaluate(`WoWAIDB.stops["${chat}"]`), null);
  assert.equal(vm.evaluate('WoWAIDB.chats[1].history[#WoWAIDB.chats[1].history].text'), 'my next question');
});

test('interrupted status releases pending UI and reload cancellation survives until confirmation', () => {
  const vm=newVM();login(vm);connect(vm);vm.run('WoWAI.Send("interrupted")');
  const id=vm.num('WoWAIDB.chats[1].pendingId'),chat=vm.evaluate('WoWAIDB.chats[1].id');
  nextSlot(vm,`{now=time(),replies={{chat="${chat}",id=${id},status="stopped",text="Bridge restarted; send a new message."}}}`);
  vm.run('STUB.now=STUB.now+10;STUB.Tick()');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].pendingId'),null);
  assert.equal(vm.evaluate('WoWAIDB.outbox'),null);
  assert.equal(vm.evaluate('WoWAIDB.chats[1].resetNext'),'true');
  vm.run('WoWAIDB.settings.mode="reload";WoWAI.Send("long run");SlashCmdList.WOWAI("stop")');
  const control=vm.num('WoWAIDB.outbox.id');
  assert.ok(vm.num('WoWAIDB.outbox.cancel')>id);
  vm.run('WoWAI.Send("new draft")');
  assert.equal(vm.num('WoWAIDB.outbox.id'),control,'draft must not overwrite the unconfirmed stop');
  vm.run(`WoWAI_Inbox={now=time(),replies={},control_acks={{session=WoWAIDB.session,id=${control}}}};STUB.FireEvent("PLAYER_LOGIN")`);
  assert.equal(vm.evaluate(`WoWAIDB.stops["${chat}"]`),null);
  assert.equal(vm.evaluate('WoWAIDB.outbox'),null);
  assert.equal(vm.evaluate('WoWAIInput.text'),'new draft');
});

test('Stop cancels a message waiting for connection before it can auto-send', () => {
 const vm=newVM();login(vm);vm.run('WoWAI.Send("do not send this");WoWAI.Stop()');
 nextSlot(vm,'{now=time(),replies={}}');vm.run('STUB.now=STUB.now+6;STUB.Tick()');
 assert.equal(vm.evaluate('WoWAIDB.chats[1].pendingId'),null);
 assert.equal(vm.evaluate('WoWAIInput.text'),'do not send this');
});

test('settings receive background models without strip requests and retain pending-send choices',()=>{
 const vm=newVM();vm.run('WoWAI_Inbox.agent="kilo";WoWAI_Inbox.agents={"claude","codex","kilo","grok","agy","hermes"}');login(vm);connect(vm);vm.run('WoWAI.SetAgent("kilo");WoWAI.ShowChatSettings()');
 assert.equal(stripRecords(vm).some(r=>r.flags==='models'),false);assert.equal(vm.evaluate('WoWAIDB.chats[1].pendingId'),null);
 const P=require('../bridge/protocol'),model={id:'kilo/fresh:free',name:'Brand new model',description:'Live catalog model',free:true,variants:['low','high'],efforts:[]};
 vm.run('STUB.onLoadAddOn = function(name)\n'+P.luaTable('WoWAI_SlotData',[],{now:1700001035000,catalogs:[{complete:true,agent:'kilo',status:'ready',items:[model],total:1,catalog_total:1,fetched_at:1700001035,can_restrict:true,default_model:'old'}]})+'\nend');
 vm.run('STUB.now=STUB.now+29;STUB.Tick()');
 vm.run('GameTooltip.SetText=function(self,text,...) assert(select("#",...)==0,"Model hover forwarded an unwanted SetText argument");self.text=text end');
 assert.equal(vm.evaluate('(function() for _,f in ipairs(STUB.frames) do if f.shown and f.model and f.model.id=="kilo/fresh:free" then f.scripts.OnEnter(f);return true end end end)()'),'true');
 assert.equal(vm.evaluate('GameTooltip.text'),'Brand new model');
 vm.run('for _,f in ipairs(STUB.frames) do if f.shown and f.model and f.model.id=="kilo/fresh:free" then f.model.name="Model | name";f.scripts.OnEnter(f) end end');
 assert.equal(vm.evaluate('GameTooltip.text'),'Model ¦ name');
 assert.equal(vm.evaluate('(function() for _,f in ipairs(STUB.frames) do if f.shown and f.model and f.model.id=="kilo/fresh:free" then f.scripts.OnClick(f);return true end end end)()'),'true');
 assert.equal(vm.evaluate('WoWAIDB.chats[1].model'),'kilo/fresh:free');
 assert.equal(vm.evaluate('(function() for _,f in ipairs(STUB.frames) do if f.shown and f.value=="high" and f.key=="variant" then f.scripts.OnClick(f);return true end end end)()'),'true');
 vm.run('WoWAI.Send("check herbs")');const job=P.jobsFromStrip(decodeStrip(vm).id,decodeStrip(vm).text).find(j=>j.text==='check herbs');assert.equal(JSON.parse(job.options).variant,'high');assert.equal(job.agent,'kilo');
 vm.run('WoWAIDB.chats[1].model="kilo/different";WoWAI.Resend()');const resent=P.jobsFromStrip(decodeStrip(vm).id,decodeStrip(vm).text).find(j=>j.id===job.id);assert.equal(JSON.parse(resent.options).model,'kilo/fresh:free');
 vm.run('WoWAI.SetAgent("codex")');assert.equal(vm.evaluate('WoWAIDB.chats[1].model'),null);assert.equal(vm.evaluate('WoWAIDB.chats[1].variant'),null);
});

test('cached settings paginate and filter locally, survive reload and reject partial catalogs',()=>{
 const vm=newVM();login(vm);
 vm.run('local items={};for i=1,27 do items[i]={id="m"..i,name=string.format("Model %02d",i),description="",free=i%2==0,variants={},efforts={"low","high"}} end; WoWAI.ReceiveModelCatalogs({{complete=true,agent="codex",status="ready",items=items,catalog_total=27,fetched_at=1700001000,default_model="m1",error=""}});WoWAI.SetAgent("codex");WoWAI.ShowChatSettings()');
 const seq=vm.num('WoWAIDB.lastSeq');
 vm.run('WoWAI.RequestModels(nil,"",3,false,false);local _,_,v=WoWAI.ChatSettingsContext();VIEW=v');
 assert.equal(vm.num('#VIEW.items'),7);assert.equal(vm.num('VIEW.pages'),3);
 vm.run('WoWAI.RequestModels(nil,"Model 02",1,false,false);local _,_,v=WoWAI.ChatSettingsContext();VIEW=v');
 assert.equal(vm.num('VIEW.total'),1);assert.equal(vm.evaluate('VIEW.items[1].id'),'m2');
 vm.run('WoWAI.RequestModels(nil,"",1,false,true);local _,_,v=WoWAI.ChatSettingsContext();VIEW=v');
 assert.equal(vm.num('VIEW.total'),13);
 vm.run('WoWAI.ReceiveModelCatalogs({{agent="codex",status="ready",items={}}}); WoWAI.ReceiveModelCatalogs({{complete=true,agent="codex",status="loading",items={}}})');
 assert.equal(vm.num('#WoWAIDB.modelCatalogs.codex.items'),27);
 vm.run('WoWAIDB.settings.mode="reload";WoWAI.ShowChatSettings();WoWAI.RequestModels(nil,"",2,true,false)');
 assert.equal(vm.num('WoWAIDB.lastSeq'),seq+1);
 assert.equal(vm.evaluate('STUB.reloaded'),'true');
 assert.equal(vm.evaluate('WoWAIDB.outbox.models'),'true');
 assert.deepEqual(JSON.parse(Buffer.from(vm.evaluate('WoWAIDB.outbox.text'),'hex')), {agent:'codex',refresh:true,complete:true});
 vm.run('WoWAI.ReceiveModelCatalogs({{chat=WoWAIDB.chats[1].id,agent="codex",request_id=WoWAIDB.outbox.id,status="ready"}})');
 assert.equal(vm.evaluate('WoWAIDB.outbox'),null);
 const saved=vm.evaluate('WoWAIDB.modelCatalogs.codex.status');assert.equal(saved,'ready');
});

test('Check updates sends an AGY catalog control and keeps the saved list on failure',()=>{
 const vm=newVM();login(vm);connect(vm);
 vm.run('WoWAI.SetAgent("agy");WoWAI.ReceiveModelCatalogs({{complete=true,agent="agy",status="ready",items={},catalog_total=0,fetched_at=1700001000}});WoWAI.ShowChatSettings()');
 vm.run('for _,f in ipairs(STUB.frames) do if f.text=="Check updates" then f.scripts.OnClick(f) end end');
 const P=require('../bridge/protocol'),frame=decodeStrip(vm);
 const job=P.jobsFromStrip(frame.id,frame.text).find(j=>j.models);
 assert.deepEqual(JSON.parse(job.text),{agent:'agy',refresh:true,complete:true});
 assert.equal(vm.evaluate('WoWAIDB.chats[1].pendingId'),null);
 vm.run('local _,_,_,_,_,_,pending=WoWAI.ChatSettingsContext();PENDING=pending');
 assert.equal(vm.evaluate('PENDING'),'true');
 vm.run('WoWAI.ReceiveModelCatalogs({{chat=WoWAIDB.chats[1].id,agent="agy",request_id='+job.id+',status="error"},{complete=true,agent="agy",status="error",error="Provider offline",items={}}})');
 vm.run('local _,_,view,_,_,_,pending=WoWAI.ChatSettingsContext();VIEW=view;PENDING=pending');
 assert.notEqual(vm.evaluate('PENDING'),'true');
 assert.equal(vm.evaluate('VIEW.status'),'ready');
 assert.equal(vm.evaluate('VIEW.error'),'Provider offline');
});

test('explicit settings controls round trip through the bridge into addon settings',()=>{
 const {bridgeFixture}=require('./bridge-fixture');
 const {root,cfg,configFile,run}=bridgeFixture();
 const cli=path.join(root,'fake-agy.js');
 fs.writeFileSync(cli,`
  if(process.argv.includes('models')){
   for(let i=1;i<=12;i++)console.log('model-'+i+'\\tModel '+i);
  }else{
   const nonce=process.env.GOBLIN_EYE_CONNECTION_NONCE;
   if(!nonce || process.argv.includes('--dangerously-skip-permissions'))process.exit(1);
   if(process.argv.includes('signed-out')){
    console.log(JSON.stringify({event:'result',result:{status:'ERROR',response:'Not logged in'}}));
    process.exit(1);
   }
   const receipt=require('crypto').createHash('sha256').update(nonce).digest('hex').slice(0,24);
   console.log(JSON.stringify({event:'result',result:{status:'SUCCESS',response:receipt}}));
  }
 `);
 fs.writeFileSync(configFile,JSON.stringify({...cfg,agent:'agy',backgroundModelDiscovery:false,agents:{agy:{path:cli}}}));

 const vm=newVM();
 login(vm);
 vm.run('WoWAI.SetAgent("agy");WoWAIDB.settings.mode="reload";WoWAI.ShowChatSettings()');
 const click=label=>vm.run(`for _,f in ipairs(STUB.frames) do if f.text==${JSON.stringify(label)} then f.scripts.OnClick(f) end end`);
 function deliver() {
  const id=vm.num('WoWAIDB.outbox.id');
  assert.ok(id>0);
  const outbox=Object.fromEntries(['session','chat','cwd','text'].map(k=>[k,vm.evaluate('WoWAIDB.outbox.'+k)]));
  const fields=Object.entries(outbox).map(([k,v])=>`["${k}"]=${JSON.stringify(v)}`).join(',');
  fs.writeFileSync(cfg.savedVariablesFile,`WoWAIDB={["outbox"]={["id"]=${id},["models"]=true,${fields}}}`);
  const result=run('--once');
  assert.equal(result.status,0,result.error?.message||result.stderr+result.stdout);
  vm.run(fs.readFileSync(cfg.inboxFile,'utf8'));
  login(vm);
  assert.equal(vm.evaluate('WoWAIDB.outbox'),null);
  return outbox;
 }
 click('Check updates');
 deliver();
 assert.equal(vm.num('#WoWAIDB.modelCatalogs.agy.items'),12);
 vm.run('WoWAI.ShowChatSettings();WoWAI.RequestModels(nil,"",2,false,false);local _,_,v=WoWAI.ChatSettingsContext();PAGE=v');
 assert.equal(vm.num('#PAGE.items'),2);

 click('Check connection');
 const job=deliver();
 const request=JSON.parse(Buffer.from(job.text,'hex').toString('utf8'));
 assert.equal(request.connection_check,true);
 assert.match(request.build,/^[a-f0-9]{12}$/);
 vm.run('local c,s,v,agents,agent,default,refreshing,err,report=WoWAI.ChatSettingsContext();REPORT=report');
 assert.match(vm.evaluate('REPORT'),/Addon: verified[\s\S]*Goblin Eye: live read-only lookup verified[\s\S]*Reply delivery: verified/);
 vm.run('WoWAIDB.chats[1].model="signed-out";WoWAI.ShowChatSettings()');
 click('Check connection');
 deliver();
 vm.run('REPORT=select(9,WoWAI.ChatSettingsContext())');
 assert.match(vm.evaluate('REPORT'),/sign-in rejected/);

 // Exercise the real bridge dispatch without opening a desktop window in tests.
 fs.writeFileSync(path.join(root,'agent-sign-in.js'), `exports.openSignIn=(agent,{cwd})=>{
  if(agent!=='claude'||cwd!==${JSON.stringify(root)})throw Error('Incorrect sign-in target');
  return Promise.resolve('Claude sign-in opened on your desktop.');
 };`);
 vm.run('WoWAI_Inbox.sign_in_agents={"claude"};WoWAI.SetAgent("claude")');
 login(vm);vm.run('WoWAI.ShowChatSettings()');
 click('Sign in');deliver();
 vm.run('REPORT=select(9,WoWAI.ChatSettingsContext())');
 assert.match(vm.evaluate('REPORT'), /Claude sign-in opened/);
 assert.equal(fs.existsSync(path.join(root,'transcripts.json')),false);
});

test('a cached Kilo timeout continues checking inbound catalogs and recovers without strip requests',()=>{
 const vm=newVM();login(vm);
 vm.run('WoWAI.SetAgent("kilo");WoWAI.ReceiveModelCatalogs({{complete=true,agent="kilo",status="error",error="Model discovery timed out. Refresh to retry.",items={}}});WoWAI.ShowChatSettings()');
 const seq=vm.num('WoWAIDB.lastSeq');
 const P=require('../bridge/protocol');
 vm.run('STUB.onLoadAddOn=function(name)\n'+P.luaTable('WoWAI_SlotData',[],{catalogs:[{complete:true,agent:'kilo',status:'ready',items:[{id:'kilo/recovered',name:'Recovered',variants:[],efforts:[]}],catalog_total:1,fetched_at:1700001000}]})+'\nend;STUB.now=STUB.now+60;WoWAI.PollSettingsCatalogs()');
 assert.equal(vm.evaluate('WoWAIDB.modelCatalogs.kilo.status'),'ready');
 assert.equal(vm.evaluate('WoWAIDB.modelCatalogs.kilo.items[1].id'),'kilo/recovered');assert.equal(vm.num('WoWAIDB.lastSeq'),seq);
});

test('Sign in sends only the selected provider as a settings control',()=>{
 const vm=newVM();
 vm.run('WoWAI_Inbox.sign_in_agents={"claude"};WoWAI_Inbox.agent="claude"');
 login(vm);connect(vm);
 vm.run('WoWAI.SetAgent("claude");WoWAI.ShowChatSettings()');
 const button='for _,f in ipairs(STUB.frames) do if f.text=="Sign in" then f.scripts.OnClick(f) end end';
 vm.run(button);
 const P=require('../bridge/protocol'),frame=decodeStrip(vm);
 const job=P.jobsFromStrip(frame.id,frame.text).find(record=>record.models);
 assert.deepEqual(JSON.parse(job.text),{agent:'claude',sign_in:true});
 assert.equal(vm.evaluate('WoWAIDB.chats[1].pendingId'),null);
 const response=P.luaTable('WoWAI_SlotData',[],{signInAgents:['claude'],connectionReports:[
  {session:job.session,chat:job.chat,id:job.id,text:'Claude sign-in opened on your desktop.'},
 ]});
 vm.run('STUB.onLoadAddOn=function()\n'+response+'\nend;STUB.now=STUB.now+10;WoWAI.SyncModelCatalogs()');
 vm.run('REPORT=select(9,WoWAI.ChatSettingsContext())');
 assert.match(vm.evaluate('REPORT'),/sign-in opened/);
 vm.run('WoWAI.SetAgent("hermes")');
 const before=vm.num('WoWAIDB.lastSeq');
 vm.run(button);
 assert.equal(vm.num('WoWAIDB.lastSeq'),before);
});

test('settings options persist in the reload outbox, and controls never become AI prompts',()=>{
 const vm=newVM();login(vm);connect(vm);vm.run('WoWAIDB.settings.mode="reload";WoWAIDB.chats[1].model="fresh-model";WoWAIDB.chats[1].effort="low";WoWAI.Send("hello")');
 const opts=JSON.parse(Buffer.from(vm.evaluate('WoWAIDB.outbox.options'),'hex').toString());assert.equal(opts.model,'fresh-model');assert.equal(opts.effort,'low');
 const vm2=newVM();login(vm2);connect(vm2);const before=vm2.num('#WoWAIDB.chats[1].history');vm2.run('SlashCmdList.WOWAI("settings")');assert.equal(vm2.num('#WoWAIDB.chats[1].history'),before);assert.equal(vm2.evaluate('WoWAIChatSettings.shown'),'true');
});

test('research tool details, URL copy and long replies are available after slot delivery', () => {
 const vm=newVM(); login(vm); connect(vm);
 vm.run('WoWAI.Send("check herbs")');
 const id=vm.num('WoWAIDB.chats[1].pendingId');
 const chat=vm.evaluate('WoWAIDB.chats[1].id');
 const P=require('../bridge/protocol');
 const body='Herbalism research.\n'.repeat(500)+'FULL REPLY END';
 const research={total:1,calls:[{id:'call',name:'goblin_eye.get_source_health',status:'completed',elapsed:1200,input:'{"market":"wow-forever"}',result:'SOURCE RESULT END',summary:'Sources are current',resources:[{label:'source',url:'https://example.org/actual-source'}]}]};
 vm.run('STUB.onLoadAddOn = function(name)\n'+P.luaTable('WoWAI_SlotData',[{chat,id,status:'done',text:body,research,resources:research.calls[0].resources}],{now:1700001012000})+'\nend');
 vm.run('STUB.now = STUB.now + 6; STUB.Tick()');
 assert.equal(vm.evaluate('WoWAIDB.chats[1].history[2].text'),body);
 assert.equal(vm.num('WoWAIDB.chats[1].history[2].research.total'),1);
 vm.run('WoWAIDB.chats[1].history[2].researchOpen=true; WoWAIDB.chats[1].history[2].toolOpen={call=true}; WoWAI.Render()');
 vm.run('GameTooltip.SetText=function(self,text,...) assert(select("#",...)==0,"Research hover passed incompatible optional text arguments");self.text=text end; for _,f in ipairs(STUB.frames) do if f.shown and f.tip and f.scripts.OnEnter then f.scripts.OnEnter(f) end end');
 assert.equal(vm.evaluate('(function() for _,f in ipairs(STUB.frames) do if f.shown and f.text=="Result" then f.scripts.OnClick(f); return true end end end)()'),'true');
 assert.equal(vm.evaluate('WoWAIResearchReader.text'),'SOURCE RESULT END');
 vm.run('WoWAI.ShowResearchDocument("Full reply", WoWAIDB.chats[1].history[2].text)');
 assert.ok(vm.num('#WoWAIResearchReader.pages')>1);
 assert.equal(vm.evaluate('table.concat(WoWAIResearchReader.pages)'),body);
 assert.equal(vm.evaluate('(function() for _,f in ipairs(STUB.frames) do if f.shown and f.text=="Source 1 - copy URL" then f.scripts.OnClick(f); return true end end end)()'),'true');
 assert.equal(vm.evaluate('WoWAICopyBox:GetText()'),'https://example.org/actual-source');
});

test('reading older messages preserves scroll position, Latest returns to the bottom',()=>{
 const vm=newVM();login(vm); vm.run('STUB.RunTimers()');
 vm.run('WoWAIScroll.scrollRange=1000; WoWAIScroll.scrollTop=200; WoWAI.Render(); STUB.RunTimers()');
 assert.equal(vm.num('WoWAIScroll:GetVerticalScroll()'),200);
 assert.equal(vm.evaluate('(function() for _,f in ipairs(STUB.frames) do if f.text=="Latest" then return f.shown end end end)()'),'true');
 vm.run('(function() for _,f in ipairs(STUB.frames) do if f.text=="Latest" then f.scripts.OnClick(f) end end end)()');
 assert.equal(vm.num('WoWAIScroll:GetVerticalScroll()'),1000);
 vm.run('WoWAIScroll.scrollRange=1500; WoWAI.Render(); STUB.RunTimers()');
 // The range grew while we were at 1000: don't pretend a manual scroll was at the new bottom.
 assert.equal(vm.num('WoWAIScroll:GetVerticalScroll()'),1000);
});

test('UTF-8 paging reconstructs every character, and font controls persist',()=>{
 const vm=newVM();login(vm);
 vm.run('TEXT=string.rep("herb Ã© ä¸­æ–‡ ðŸŒ¿\\n",500); PAGES=WoWAI.ResearchPages(TEXT,57)');
 assert.equal(vm.evaluate('table.concat(PAGES)'),vm.evaluate('TEXT'));
 for(let i=1;i<=vm.num('#PAGES');i++) assert.ok(!vm.evaluate(`PAGES[${i}]`).includes('\ufffd'));
 const size=vm.num('WoWAIDB.settings.fontSize');
 vm.run('(function() for _,f in ipairs(STUB.frames) do if f.text=="A+" then f.scripts.OnClick(f) end end end)()');
 assert.equal(vm.num('WoWAIDB.settings.fontSize'),size+1);
});

test('document search finds plain text across page boundaries and wraps without changing focus',()=>{
 const vm=newVM();login(vm);
 vm.run('PAGES={"herb rare", "flower and RAREflower"}; PAGE,POS=WoWAI.ResearchFindPage(PAGES,"rareflower",0)');
 assert.equal(vm.num('PAGE'),1);assert.equal(vm.num('POS'),6);
 vm.run('PAGE,POS=WoWAI.ResearchFindPage(PAGES,"rareflower",POS)');
 assert.equal(vm.num('PAGE'),2);
 vm.run('PAGE,POS=WoWAI.ResearchFindPage(PAGES,"rareflower",POS)');
 assert.equal(vm.num('PAGE'),1);
 assert.equal(vm.evaluate('WoWAI.ResearchFindPage(PAGES,"[.*]",0)'),null,'patterns are literal');
 vm.run('WoWAI.ShowResearchDocument("result",string.rep("herb ",800).."target item"); WoWAIResearchReader.find:SetText("target item"); WoWAIResearchReader.find.scripts.OnEnterPressed()');
 assert.ok(vm.num('WoWAIResearchReader.page')>1);
 assert.equal(vm.evaluate('WoWAIResearchReader.findStatus.text'),'Found on page 2');
 assert.equal(vm.evaluate('STUB.focus'),null,'opening the reader does not steal keyboard focus');
});

test('unchanged history skips text measurement while progress, font and tool toggles invalidate correctly',()=>{
 const vm=newVM();login(vm);
 vm.run('local c=WoWAIDB.chats[1]; c.history={}; for i=1,200 do c.history[i]={role="assistant",text="history "..i,t=i} end; WoWAI.Render(); STUB.measurements=0; WoWAI.Render()');
 assert.equal(vm.num('STUB.measurements'),0);
 const oldMisses=vm.num('WoWAI.GetRenderStats().misses');
 vm.run('WoWAIDB.chats[1].history[200].text="updated"; WoWAI.Render()');
 assert.equal(vm.num('WoWAI.GetRenderStats().misses'),oldMisses+1);
 vm.run('STUB.measurements=0; WoWAIDB.settings.fontSize=18; WoWAI.Render()');
 assert.equal(vm.num('STUB.measurements'),200);
 vm.run('local c=WoWAIDB.chats[1]; c.history={{role="assistant",text="research",researchOpen=true,research={total=1,calls={{id="a",name="lookup",status="completed",input="{}",result="found"}}}}}; WoWAI.Render()');
 const before=vm.num('WoWAI.GetRenderStats().misses');
 vm.run('(function() for _,f in ipairs(STUB.frames) do if f.shown and f.text=="[+] Done: lookup" then f.scripts.OnClick(f); return end end end)()');
 assert.equal(vm.evaluate('WoWAIDB.chats[1].history[1].toolOpen.a'),'true');
 assert.equal(vm.num('WoWAI.GetRenderStats().misses'),before+1);
 assert.equal(vm.evaluate('(function() for _,f in ipairs(STUB.frames) do if f.shown and f.text=="Result" then return true end end end)()'),'true');
});

test('implicit keypress and combat-end UI reloads stay disabled',()=>{
 const vm=newVM();login(vm);
 vm.run('WoWAIDB.settings.autoRefresh=true; SlashCmdList.WOWAI("auto on"); STUB.combat=true; SlashCmdList.WOWAI("reload"); STUB.combat=false; STUB.FireEvent("PLAYER_REGEN_ENABLED")');
 assert.equal(vm.evaluate('STUB.reloaded'),'false');
 assert.equal(vm.evaluate('(function() for _,f in ipairs(STUB.frames) do if f.scripts.OnKeyDown then return true end end return false end)()'),'false');
 vm.run('SlashCmdList.WOWAI("reload")');
 assert.equal(vm.evaluate('STUB.reloaded'),'true','explicit user reload remains available');
});

test('evidence cards expand, copy and open results; Ask more only drafts and preserves existing text',()=>{
 const vm=newVM();login(vm);connect(vm);
 const E=require('../bridge/evidence'),P=require('../bridge/protocol');
 const fixture=JSON.parse(fs.readFileSync(path.join(__dirname,'fixtures/evidence.json'),'utf8'));
 const research={calls:[{id:'depth',name:'get_market_depth',result:'FULL PRICE RESULT',status:'completed'}],...E.cardsForCalls([{id:'depth',name:'goblin_eye.get_market_depth',status:'completed',raw_result:fixture.depth}])};
 vm.run('WoWAIDB.chats[1].history={{role="assistant",text="Market evidence",research='+P.luaTable('CARD_FIXTURE',[{research}]).match(/research = (.*),\n/)[1]+'}}; WoWAI.Render()');
 const click=label=>vm.run('(function() for _,f in ipairs(STUB.frames) do if f.shown and f.text=='+JSON.stringify(label)+' then f.scripts.OnClick(f); return end end error("button missing") end)()');
 click('[+] Evidence - 1 cards');
 click('Details');assert.equal(vm.evaluate('(function() for _,f in ipairs(STUB.frames) do if f.evidenceCard and f.body.text:find("Gathering requirement: Unknown",1,true) then return true end end end)()'),'true');
 click('Copy card');assert.ok(vm.evaluate('WoWAICopyBox.text').includes('Source: local-ahledger'));
 click('Tool result');assert.equal(vm.evaluate('WoWAIResearchReader.text'),'FULL PRICE RESULT');
 vm.run('WoWAIInput:SetText(""); STUB.focus=nil');
 const sequence=vm.num('WoWAIDB.lastSeq');click('Ask more');
 assert.ok(vm.evaluate('WoWAIInput.text').includes('item ID 2453'));
 assert.equal(vm.num('WoWAIDB.lastSeq'),sequence);assert.equal(vm.evaluate('WoWAIDB.chats[1].pendingId'),null);
 vm.run('WoWAIInput:SetText("my unfinished question")');click('Ask more');
 assert.equal(vm.evaluate('WoWAIInput.text'),'my unfinished question');assert.ok(vm.evaluate('WoWAICopyBox.text').includes('item ID 2453'));
});

test('evidence cards page three at a time, collapse and keep cached layouts across ordinary refreshes',()=>{
 const vm=newVM();login(vm);
 vm.run('local cards={}; for i=1,7 do cards[i]={key="card"..i,type="price",title="Item "..i,badge="Listed asks",headline="1g",item_id=i,market_key="local",source_key="test",captured_at="",captured_epoch=0,fields={},notes={},tool_id="tool"} end; WoWAIDB.chats[1].history={{role="assistant",text="shortlist",research={cards=cards,calls={}}}}; WoWAI.Render()');
 const visible=()=>vm.num('(function() local n=0; for _,f in ipairs(STUB.frames) do if f.evidenceCard and f.shown then n=n+1 end end return n end)()');
 assert.equal(visible(),0);
 vm.run('(function() for _,f in ipairs(STUB.frames) do if f.text=="[+] Evidence - 7 cards" then f.scripts.OnClick(f); return end end end)()');
 assert.equal(visible(),3);
 vm.run('(function() for _,f in ipairs(STUB.frames) do if f.text=="Cards >" then f.scripts.OnClick(f); return end end end)()');
 assert.equal(vm.num('WoWAIDB.chats[1].history[1].evidencePage'),2);assert.equal(visible(),3);
 vm.run('(function() for _,f in ipairs(STUB.frames) do if f.text=="Cards >" then f.scripts.OnClick(f); return end end end)()');
 assert.equal(visible(),1);
 vm.run('STUB.measurements=0; WoWAI.Render()');assert.equal(vm.num('STUB.measurements'),0);
 vm.run('(function() for _,f in ipairs(STUB.frames) do if f.text=="[-] Evidence - 7 cards" then f.scripts.OnClick(f); return end end end)()');
 assert.equal(visible(),0);
 vm.run('(function() for _,f in ipairs(STUB.frames) do if f.text=="[+] Evidence - 7 cards" then f.scripts.OnClick(f); return end end end)()');
 assert.equal(visible(),1);
});

test('evidence capture labels distinguish exact scans, date-only aggregates and unknown time',()=>{
 const vm=newVM();login(vm);
 assert.equal(vm.evaluate('WoWAI.EvidenceStamp({type="price",captured_epoch=1000},4600)'),'Scan: 1h 0m ago');
 assert.equal(vm.evaluate('WoWAI.EvidenceStamp({capture_precision="date",captured_at="2026-10-04"},4600)'),'Daily record: 2026-10-04 (time unknown)');
 assert.equal(vm.evaluate('WoWAI.EvidenceStamp({type="price"},4600)'),'Scan time unknown');
 assert.equal(vm.evaluate('WoWAI.EvidenceStamp({type="price",captured_epoch=5000},4600)'),'Capture timestamp is in the future');
});

test('Read full reply resets a disabled card-paging button when a bubble is reused',()=>{
 const vm=newVM();login(vm);
 vm.run('local cards={}; for i=1,4 do cards[i]={key="card"..i,type="price",title="Item",badge="Listed asks",headline="1g",item_id=i,market_key="local",source_key="test",captured_at="",captured_epoch=0,fields={},notes={},tool_id="tool"} end; WoWAIDB.chats[1].history={{role="system",text="short",research={cards=cards,calls={}}}}; WoWAI.Render()');
 vm.run('(function() for _,f in ipairs(STUB.frames) do if f.text=="[+] Evidence - 4 cards" then f.scripts.OnClick(f); return end end end)()');
 assert.equal(vm.evaluate('(function() for _,f in ipairs(STUB.frames) do if f.text=="< Cards" then return f:IsEnabled() end end end)()'),'false');
 vm.run('WoWAIDB.chats[1].history={{role="assistant",text=string.rep("long reply ",800)}}; WoWAI.Render()');
 assert.equal(vm.evaluate('(function() for _,f in ipairs(STUB.frames) do if f.text=="Read full reply" then if not f:IsEnabled() then error("disabled") end; f.scripts.OnClick(f); return true end end end)()'),'true');
 assert.equal(vm.evaluate('WoWAIResearchReader.text'),vm.evaluate('WoWAIDB.chats[1].history[1].text'));
});

test('voice buttons send audio controls without an agent prompt or pending reply',()=>{
 const vm=newVM();login(vm);connect(vm);
 vm.run('WoWAIDB.chats[1].history={{role="assistant",text="Detail",speech_key="unique-reply-key"}}; WoWAI.Render()');
 vm.run('for _,f in ipairs(STUB.frames) do if f.text=="Play TL;DR" and f.shown then f.scripts.OnClick(f); break end end');
 let rec=stripRecords(vm).find(r=>r.flags==='voice=listen');assert.ok(rec);assert.equal(rec.text,'unique-reply-key');assert.equal(vm.evaluate('WoWAIDB.chats[1].pendingId'),null);assert.equal(vm.num('#WoWAIDB.chats[1].history'),1);
 vm.run('SlashCmdList.WOWAI("voice volume 80")');rec=stripRecords(vm).find(r=>r.flags==='voice=volume');assert.equal(rec.text,'80');
 vm.run('SlashCmdList.WOWAI("voice status")');assert.equal(vm.evaluate('WoWAIVoiceSettings.shown'),'true');
 vm.run('for _,f in ipairs(STUB.frames) do if f.text=="Auto on" then f.scripts.OnClick(f); break end end');assert.ok(stripRecords(vm).some(r=>r.flags==='voice=on'));
 vm.run('SlashCmdList.WOWAI("voice unknown nonsense")');assert.equal(vm.evaluate('WoWAIDB.chats[1].pendingId'),null,'invalid voice commands never become agent requests');
});
test('voice reload control uses the saved outbox without adding history',()=>{
 const vm=newVM();login(vm);vm.run('SlashCmdList.WOWAI("mode reload")');
 const before=vm.num('#WoWAIDB.chats[1].history');vm.run('SlashCmdList.WOWAI("voice rate -1")');
 assert.equal(vm.evaluate('WoWAIDB.outbox.voice'),'rate');assert.equal(vm.evaluate('WoWAIDB.outbox.text'),Buffer.from('-1').toString('hex'));assert.equal(vm.evaluate('STUB.reloaded'),'true');assert.equal(vm.num('#WoWAIDB.chats[1].history'),before);assert.equal(vm.evaluate('WoWAIDB.chats[1].pendingId'),null);
});

test('voice status follows late generation/playback completion after the Play acknowledgment',()=>{
 const vm=newVM();vm.run('WoWAI_Inbox.speech={busy=true,profile="desktop",phase="Playing"}');login(vm);connect(vm);
 nextSlot(vm,'{now=time(),speech={busy=true,profile="desktop",phase="Playing"},replies={}}');vm.run('STUB.now=STUB.now+16;STUB.Tick()');
 vm.run('WoWAI.ShowVoiceSettings()');assert.equal(vm.evaluate('(function() for _,f in ipairs(STUB.frames) do if f.text=="Play TL;DR" and f:IsShown() then return f:IsEnabled() end end end)()'),'false');
 const loadedCount='(function() local n=0; for _ in pairs(STUB.loaded) do n=n+1 end; return n end)()';
 const before=vm.num(loadedCount);nextSlot(vm,'{now=time(),speech={busy=false,profile="desktop",phase="Idle"},replies={}}');vm.run('STUB.now=STUB.now+16;STUB.Tick()');
 assert.ok(vm.num(loadedCount)>before);assert.equal(vm.evaluate('WoWAI.SpeechInfo().busy'),'false');assert.equal(vm.evaluate('(function() for _,f in ipairs(STUB.frames) do if f.text=="Play TL;DR" and f:IsShown() then return f:IsEnabled() end end end)()'),'true');
 const idle=vm.num(loadedCount);vm.run('STUB.now=STUB.now+16;STUB.Tick()');assert.equal(vm.num(loadedCount),idle,'audio polling stops once playback finishes');
 vm.run('for _,f in ipairs(STUB.frames) do if f.text=="Test voice" and f:IsShown() then f.scripts.OnClick(f) end end');assert.ok(stripRecords(vm).some(r=>r.flags==='voice=preview'));
});
test('an idle audio acknowledgment refreshes voice settings without waiting for an agent reply',()=>{
 const vm=newVM();vm.run('STUB.sounds["Interface\\\\AddOns\\\\WoWAI\\\\ctl\\\\valid.wav"]=true');login(vm);connect(vm);vm.run('WoWAI.Voice("volume","80")');
 const rec=stripRecords(vm).find(r=>r.flags==='voice=volume');const slot=String(((rec.id-1)%200)+1).padStart(3,'0');
 nextSlot(vm,'{now=time(),speech={enabled=false,mode="summary",volume=80,rate=0,error=""},replies={}}');
 vm.run(`STUB.sounds["Interface\\\\AddOns\\\\WoWAI\\\\ack\\\\${slot}.wav"] = true; STUB.Tick()`);
 assert.equal(vm.num('WoWAI.SpeechInfo().volume'),80);assert.equal(vm.evaluate('WoWAIDB.chats[1].pendingId'),null);
 assert.ok(!stripRecords(vm).some(r=>r.id===rec.id));
});
test('audio settings fall back to one slot refresh when the sound channel is unavailable',()=>{
 const vm=newVM();login(vm);connect(vm);vm.run('WoWAI.Voice("volume","80")');const rec=stripRecords(vm).find(r=>r.flags==='voice=volume');const session=vm.evaluate('WoWAIDB.session');
 nextSlot(vm,`{now=time(),speech={enabled=false,mode="summary",volume=80,rate=0,error=""},speech_acks={{session="${session}",id=${rec.id}}},replies={}}`);
 vm.run('STUB.now=STUB.now+5; STUB.Tick()');assert.equal(vm.num('WoWAI.SpeechInfo().volume'),80);assert.ok(!stripRecords(vm).some(r=>r.id===rec.id));
});
test('completed reply speech reference reaches the Listen buttons and bridge settings reach the popup',()=>{
 const vm=newVM();login(vm);connect(vm);vm.run('WoWAI.Send("Herbs")');const id=vm.num('WoWAIDB.chats[1].pendingId');const chat=vm.evaluate('WoWAIDB.chats[1].id');
 nextSlot(vm,`{now=time(),speech={enabled=true,mode="summary",volume=50,rate=1,voice="David",error=""},replies={{chat="${chat}",id=${id},status="done",text="Reply",speech_key="stable-key"}}}`);
 vm.run('STUB.now = STUB.now + 6; STUB.Tick()');assert.equal(vm.evaluate('WoWAIDB.chats[1].history[#WoWAIDB.chats[1].history].speech_key'),'stable-key');assert.equal(vm.evaluate('WoWAI.SpeechInfo().enabled'),'true');
 vm.run('WoWAI.ShowVoiceSettings()');assert.ok(vm.evaluate('WoWAIVoiceSettings.status.text').includes('David'));
});
test('addon loads, builds its UI and creates a first chat', () => {
  const vm = newVM();
  login(vm);
  assert.equal(vm.num('#WoWAIDB.chats'), 1);
  assert.equal(vm.evaluate('WoWAIDB.chats[1].name'), 'Chat 1');
  assert.equal(vm.evaluate('WoWAIFrame ~= nil'), 'true');
  assert.equal(vm.evaluate('WoWAIMini ~= nil'), 'true');
  assert.equal(vm.num('#STUB.tickers'), 1);
  assert.equal(vm.evaluate('SlashCmdList.WOWAI ~= nil'), 'true');
  assert.deepEqual([1, 2, 3, 4, 5].map(i => vm.evaluate('SLASH_WOWAI' + i)), ['/wow-ai', '/wowai', '/wow-claude', '/ai', '/ask'], 'the old command name and the short forms are aliases');
  assert.equal(vm.evaluate('SlashCmdList.WOWAIASK'), null, '/ai is an alias of the one command, not a handler of its own');
});

test('hello goes out on the strip after login', () => {
  const vm = newVM();
  login(vm);
  vm.run('STUB.RunTimers()'); // C_Timer.After(3, SayHello)
  const recs = stripRecords(vm);
  assert.equal(recs.length, 1);
  assert.equal(recs[0].flags, 'h;c', 'a hello always carries the game context');
  assert.equal(recs[0].text, '');
  assert.equal(recs[0].session, vm.evaluate('WoWAIDB.session'));
});

test('outbound records replace field separators inside user text', () => {
  const vm = newVM();
  login(vm);
  connect(vm);
  vm.run('WoWAI.Send("wire" .. string.char(30, 31) .. "safe")');
  const rec = stripRecords(vm).find(r => r.text === 'wire  safe');
  assert.ok(rec, 'the record keeps the full message as one wire field');
});

test('every chat message carries sender identity, including alt changes, without research context', () => {
  const vm = newVM(); login(vm); connect(vm);
  vm.run('WoWAI.Send("hello world")');
  const first = stripRecords(vm).find(r => r.text === 'hello world');
  assert.match(first.ctx, /Character: Testchar\nRealm: Test Realm/);
  assert.ok(!first.ctx.includes('level') && !first.ctx.includes('Zone:'));
  vm.run('UnitName=function() return "Other Player" end; GetRealmName=function() return "Other Realm" end; WoWAI.NewChat("Second"); WoWAI.Send("who am I")');
  assert.match(stripRecords(vm).find(r => r.text === 'who am I').ctx, /Character: Other Player\nRealm: Other Realm/);
  assert.equal(Buffer.from(vm.evaluate('WoWAIDB.outbox.ctx'), 'hex').toString(), stripRecords(vm).find(r => r.text === 'who am I').ctx);
  vm.run('SlashCmdList.WOWAI("context on")');
  assert.equal(vm.evaluate('WoWAIDB.settings.context'), 'false');
});

test('a shift-clicked link lands in the focused input and is sent as its name plus tooltip', () => {
  const vm = newVM();
  login(vm);
  connect(vm);
  const link = '|cff1eff00|Hitem:2140:0:0:0:0:0:0:0:60:0:0|h[Fine Longsword]|h|r';
  vm.run(`STUB.tooltips["item:2140:0:0:0:0:0:0:0:60:0:0"] = { "Fine Longsword", { "Main Hand", "Sword" }, { "17 - 33 Damage", "Speed 2.70" }, "Requires Level 14" }`);
  // Without focus the link is left alone (shift-click keeps its normal meaning).
  vm.run(`WoWAIInput:SetText("is this good for me? "); WoWAIInput:ClearFocus(); ChatFrameUtil.InsertLink("${link}")`);
  assert.equal(vm.evaluate('WoWAIInput:GetText()'), 'is this good for me? ');
  // The client's own path (bags, spellbook, quest log all end here): ChatFrameUtil.InsertLink.
  vm.run(`WoWAIInput:SetFocus(); ChatFrameUtil.InsertLink("${link}")`);
  assert.equal(vm.evaluate('WoWAIInput:GetText()'), 'is this good for me? ' + link);
  // The old global name is not hooked as well, so nothing is inserted twice.
  vm.run(`ChatEdit_InsertLink("${link}")`);
  assert.equal(vm.evaluate('WoWAIInput:GetText()'), 'is this good for me? ' + link + link, 'the alias reaches the one hook exactly once');
  vm.run(`WoWAIInput:SetText("is this good for me? ${link}")`);
  vm.run('WoWAI.SendFromInput()');
  const expected = [
    'is this good for me? [Fine Longsword]',
    '',
    '--- Linked from the game ---',
    '[Fine Longsword] item 2140 (Uncommon)',
    '  Fine Longsword',
    '  Main Hand  Sword',
    '  17 - 33 Damage  Speed 2.70',
    '  Requires Level 14',
  ].join('\n');
  const rec = stripRecords(vm).find(r => r.text.startsWith('is this good'));
  assert.equal(rec.text, expected);
  assert.equal(vm.evaluate('WoWAIDB.chats[1].history[#WoWAIDB.chats[1].history].text'), expected, 'the transcript shows what was sent');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].name'), 'Is this good for me');
  // Bare links (no colour) and repeated links: one block each, tooltip or not.
  vm.run('RESULT = (WoWAI.ExpandLinks("x |Hspell:1978|h[Serpent Sting]|h y |Hspell:1978|h[Serpent Sting]|h"))');
  assert.equal(vm.evaluate('RESULT'), 'x [Serpent Sting] y [Serpent Sting]\n\n--- Linked from the game ---\n[Serpent Sting] spell 1978');
  vm.run('RESULT, COUNT = WoWAI.ExpandLinks("plain text | with a pipe")');
  assert.equal(vm.evaluate('RESULT'), 'plain text | with a pipe');
  assert.equal(vm.evaluate('COUNT'), '0');
});

test('deleting a chat tells the bridge to forget it, and a restore never brings it back', () => {
  const vm = newVM();
  login(vm);
  connect(vm);
  vm.run('WoWAI.NewChat("Second")');
  assert.equal(vm.num('#WoWAIDB.chats'), 2);
  const gone = vm.evaluate('WoWAIDB.chats[2].id');
  vm.run(`WoWAI.DeleteChat("${gone}")`);
  assert.equal(vm.num('#WoWAIDB.chats'), 1);
  // A forget record for that chat is on the strip and remembered until acked.
  const rec = stripRecords(vm).find(r => r.flags === 'd');
  assert.ok(rec, 'forget record on the strip');
  assert.equal(rec.chat, gone);
  assert.equal(rec.text, '');
  assert.equal(vm.evaluate(`WoWAIDB.forget["${gone}"] ~= nil`), 'true');
  // A restore that still lists the chat is ignored for it.
  const token = vm.evaluate('WoWAIDB.session');
  nextSlot(vm, `{ now = time(), cwd = "", replies = {}, restore = { token = "${token}", chats = { { id = "${gone}", name = "Second", cwd = "", messages = { { role = "user", text = "old", id = 1, t = 1 } } } } } }`);
  vm.run('WoWAI.Connect(); STUB.now = STUB.now + 6; STUB.Tick()');
  assert.equal(vm.num('#WoWAIDB.chats'), 1, 'deleted chat not restored');
  // The bridge acks the forget record: it leaves the strip and the memory.
  const slot = String(rec.id).padStart(3, '0');
  vm.run(`STUB.sounds["Interface\\\\AddOns\\\\WoWAI\\\\ack\\\\${slot}.wav"] = true; STUB.Tick()`);
  assert.equal(vm.evaluate(`WoWAIDB.forget["${gone}"]`), null, 'forgotten once acked');
  assert.ok(!stripRecords(vm).find(r => r.flags === 'd'), 'forget record left the strip');
});

test('until the bridge answers, Connect replaces Send and a message stays in the box', () => {
  const vm = newVM();
  login(vm);
  vm.run('WoWAI.Toggle(true)');
  assert.equal(vm.evaluate('WoWAI.IsConnected()'), 'false');
  const texts = () => vm.evaluate('table.concat(STUB.texts, "|")');
  assert.ok(texts().includes('Not connected - start the bridge, then click Connect'));
  // Sending while disconnected puts the text back in the box and starts a connect attempt.
  vm.run('WoWAIInput:SetText("fix the bug"); WoWAI.SendFromInput()');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].pendingId'), null, 'nothing sent');
  assert.equal(vm.evaluate('WoWAIInput:GetText()'), 'fix the bug', 'message kept in the box');
  const hello = stripRecords(vm);
  assert.equal(hello.length, 1);
  assert.equal(hello[0].flags, 'h;c', 'a hello went out instead');
  assert.ok(texts().includes('Connecting...'));
  assert.ok(texts().includes('your message goes out as soon as it answers'));
  // No answer within CONNECT_WAIT: the attempt is reported as failed, Connect is back.
  vm.run('STUB.now = STUB.now + 20; STUB.Tick()');
  assert.equal(vm.evaluate('WoWAI.IsConnected()'), 'false');
  assert.ok(texts().includes('No answer from the bridge'));
  assert.equal(vm.evaluate('WoWAIInput:GetText()'), 'fix the bug', 'message still in the box after a failed attempt');
  // Click Connect again; this time the bridge answers the hello poll. Nothing was
  // queued by that click, so the message waits for the user.
  vm.run('WoWAI.Connect()');
  nextSlot(vm, '{ now = time(), cwd = "C:\\\\proj", replies = {} }');
  vm.run('STUB.now = STUB.now + 6; STUB.Tick()');
  assert.equal(vm.evaluate('WoWAI.IsConnected()'), 'true');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].pendingId'), null, 'a plain Connect sends nothing by itself');
  vm.run('WoWAI.SendFromInput()');
  assert.ok(vm.num('WoWAIDB.chats[1].pendingId') >= 1, 'the kept message goes out once connected');
  assert.ok(stripRecords(vm).find(r => r.text === 'fix the bug'));
});

test('a message sent while disconnected goes out by itself once the bridge answers', () => {
  const vm = newVM();
  login(vm);
  vm.run('WoWAI.Toggle(true)');
  vm.run('WoWAIInput:SetText("fix the bug"); WoWAI.SendFromInput()');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].pendingId'), null, 'nothing sent yet');
  // The bridge answers the hello poll: the queued message follows without a second click.
  nextSlot(vm, '{ now = time(), cwd = "C:\\\\proj", replies = {} }');
  vm.run('STUB.now = STUB.now + 6; STUB.Tick()');
  assert.equal(vm.evaluate('WoWAI.IsConnected()'), 'true');
  assert.ok(vm.num('WoWAIDB.chats[1].pendingId') >= 1, 'queued message went out on connect');
  assert.ok(stripRecords(vm).find(r => r.text === 'fix the bug'));
  assert.equal(vm.evaluate('WoWAIInput:GetText()'), '', 'box cleared after the auto-send');
  // Only once: a later reconnect sends nothing.
  vm.run('WoWAI.Connect()');
  nextSlot(vm, '{ now = time(), cwd = "C:\\\\proj", replies = {} }');
  vm.run('STUB.now = STUB.now + 6; STUB.Tick()');
  assert.equal(stripRecords(vm).filter(r => r.text === 'fix the bug').length, 1);
});

test('without the sound channel, the light stays green between idle slot polls', () => {
  // The stub has no ctl/valid.wav, so the login self-test disables the sound
  // channel: the addon is in "slot checks only" mode, like a client whose
  // PlaySoundFile reports every file as playable.
  const vm = newVM();
  login(vm);
  connect(vm);
  assert.equal(vm.evaluate('WoWAI.BridgeState()'), 'ok');
  // 90 s of silence used to mean "stale"; with no beats to hear that is normal.
  vm.run('STUB.now = STUB.now + 200; STUB.Tick()');
  assert.equal(vm.evaluate('WoWAI.BridgeState()'), 'ok', 'still green after 200 s');
  assert.equal(vm.evaluate('WoWAI.IsConnected()'), 'true');
  // 10 minutes in, the idle poll spends a slot; the bridge's clock in it keeps the light green.
  vm.run('STUB.loadCount = 0; STUB.onLoadAddOn = function(name) STUB.loadCount = STUB.loadCount + 1; WoWAI_SlotData = { now = time(), cwd = "", replies = {} } end');
  vm.run('STUB.now = STUB.now + 410; STUB.Tick()');
  assert.equal(vm.num('STUB.loadCount'), 1, 'one idle poll');
  assert.equal(vm.evaluate('WoWAI.BridgeState()'), 'ok', 'green again after the idle poll');
  // A bridge that really is gone still shows: no slot answers, and the light drops.
  vm.run('STUB.onLoadAddOn = function(name) WoWAI_SlotData = nil end');
  vm.run('STUB.now = STUB.now + 800; STUB.Tick()');
  assert.equal(vm.evaluate('WoWAI.BridgeState()'), 'stale');
  vm.run('STUB.now = STUB.now + 700; STUB.Tick()');
  assert.equal(vm.evaluate('WoWAI.BridgeState()'), 'down');
});

test('the Folder... menu item (right-click a chat) opens a prompt that sets the chat folder like /wow-ai cd', () => {
  const vm = newVM();
  login(vm);
  vm.run('WoWAI.FolderPrompt()');
  assert.equal(vm.evaluate('STUB.popup.which'), 'WOWAI_FOLDER');
  assert.equal(vm.evaluate('STUB.popup.data.cwd'), '');
  // Accept the dialog the way the game would: an edit box holding the new path.
  vm.run(`
    local dialog = { editBox = { GetText = function() return "  ..\\\\realms " end } }
    StaticPopupDialogs.WOWAI_FOLDER.OnAccept(dialog, STUB.popup.data)`);
  assert.equal(vm.evaluate('WoWAIDB.chats[1].cwd'), '..\\realms');
  assert.ok(vm.evaluate('WoWAIDB.chats[1].history[#WoWAIDB.chats[1].history].text').includes('relative to'));
  vm.run('WoWAI.FolderPrompt()');
  assert.equal(vm.evaluate('STUB.popup.data.cwd'), '..\\realms', 'prompt is prefilled with the current folder');
  // A full path gets no "relative to" note; empty goes back to the default.
  vm.run('WoWAI.SetFolder("C:\\\\other")');
  assert.ok(!vm.evaluate('WoWAIDB.chats[1].history[#WoWAIDB.chats[1].history].text').includes('relative to'));
  vm.run('WoWAI.SetFolder("")');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].cwd'), '');
});

test('a sent message is encoded on the strip with the chat folder, then a slot reply finishes it', () => {
  const vm = newVM();
  login(vm);
  connect(vm);
  vm.run('SlashCmdList.WOWAI("cd realms")');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].cwd'), 'realms');
  vm.run('WoWAI.Send("hello world")');
  const chatId = vm.evaluate('WoWAIDB.chats[1].id');
  const id = vm.num('WoWAIDB.chats[1].pendingId');
  assert.ok(id >= 1);
  const rec = stripRecords(vm).find(r => r.text === 'hello world');
  assert.ok(rec, 'message record on the strip');
  assert.equal(rec.chat, chatId);
  assert.equal(rec.id, id);
  assert.equal(rec.cwd, 'realms');
  assert.equal(rec.flags, 'c');
  // The chat took its title from the first message.
  assert.equal(vm.evaluate('WoWAIDB.chats[1].name'), 'Hello world');

  nextSlot(vm, `{ now = time(), cwd = "C:\\\\proj", replies = { { chat = "${chatId}", id = ${id}, status = "done", text = "hi back", cwd = "x", session = "s" } } }`);
  vm.run('STUB.now = STUB.now + 6; STUB.Tick()'); // first scheduled poll is 5 s after sending
  assert.equal(vm.evaluate('WoWAIDB.chats[1].pendingId'), null);
  assert.equal(vm.evaluate('WoWAIDB.chats[1].history[#WoWAIDB.chats[1].history].role'), 'assistant');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].history[#WoWAIDB.chats[1].history].text'), 'hi back');
  assert.ok(vm.evaluate('table.concat(STUB.prints, "\\n")').includes('hi back'), 'reply echoed to the game chat');
  assert.equal(vm.evaluate('WoWAIStrip.shown'), 'false', 'strip cleared once nothing is pending');

  // The bridge's default folder arrived with the slot and is what "/wow-ai cd" reports.
  vm.run('SlashCmdList.WOWAI("cd")');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].cwd'), '');
  assert.ok(vm.evaluate('WoWAIDB.chats[1].history[#WoWAIDB.chats[1].history].text').includes('C:\\proj'));
});

test('a denied reply shows Allow, and Allow resends with the rules as flags', () => {
  const vm = newVM();
  login(vm);
  connect(vm);
  vm.run('WoWAI.Send("search for it")');
  const chatId = vm.evaluate('WoWAIDB.chats[1].id');
  const id = vm.num('WoWAIDB.chats[1].pendingId');
  nextSlot(vm, `{ now = time(), cwd = "", replies = { { chat = "${chatId}", id = ${id}, status = "done", text = "need permission", denied = { "WebSearch", "Bash(cargo:*)" } } } }`);
  vm.run('STUB.now = STUB.now + 6; STUB.Tick()');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].history[#WoWAIDB.chats[1].history].denied[2]'), 'Bash(cargo:*)');
  vm.run(`WoWAI.Allow("${chatId}", { "WebSearch", "Bash(cargo:*)" })`);
  const rec = stripRecords(vm).find(r => r.flags.includes('allow='));
  assert.ok(rec, 'allow record on the strip');
  assert.equal(rec.flags, 'allow=WebSearch,Bash(cargo:*);c');
  assert.equal(rec.id, id + 1);
});

test('a chat can pick its agent: the strip says so, replies are labelled by their writer, unknown names are refused', () => {
  const vm = newVM();
  login(vm);
  // The hello slot carries the bridge's default agent and the ones it knows.
  vm.run('STUB.RunTimers()');
  const slot = replies => `{ now = time(), cwd = "", agent = "claude", agents = { "claude", "codex", "grok" }, replies = { ${replies || ''} } }`;
  nextSlot(vm, slot());
  vm.run('STUB.now = STUB.now + 6; STUB.Tick()');
  assert.equal(vm.evaluate('WoWAI.IsConnected()'), 'true');
  const texts = () => vm.evaluate('table.concat(STUB.texts, "|")');
  assert.ok(texts().includes('agent: Claude (bridge default)'), 'the cwd line names the bridge default');
  // Without an agent of its own the chat sends no agent flag, and the reply is labelled Claude.
  vm.run('WoWAI.Send("hello")');
  const chatId = vm.evaluate('WoWAIDB.chats[1].id');
  let rec = stripRecords(vm).find(r => r.text === 'hello');
  assert.equal(rec.flags, 'c');
  assert.equal(vm.evaluate('WoWAIDB.outbox.agent'), null);
  const id = vm.num('WoWAIDB.chats[1].pendingId');
  nextSlot(vm, slot(`{ chat = "${chatId}", id = ${id}, status = "done", text = "hi", agent = "claude" }`));
  vm.run('STUB.now = STUB.now + 6; STUB.Tick()');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].history[#WoWAIDB.chats[1].history].role'), 'assistant');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].history[#WoWAIDB.chats[1].history].agent'), 'claude');
  assert.ok(vm.evaluate('table.concat(STUB.prints, "\\n")').includes('[Claude · '), 'the game chat echo names the agent');
  // Switch this chat to Codex: the next message carries agent=codex, on both transports.
  vm.run('SlashCmdList.WOWAI("agent Codex")');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].agent'), 'codex');
  assert.ok(vm.evaluate('WoWAIDB.chats[1].history[#WoWAIDB.chats[1].history].text').includes('agent set to Codex'));
  vm.run('WoWAI.Send("now with codex")');
  rec = stripRecords(vm).find(r => r.text === 'now with codex');
  assert.equal(rec.flags, 'agent=codex;c');
  assert.equal(vm.evaluate('WoWAIDB.outbox.agent'), 'codex');
  assert.ok(texts().includes('agent: Codex   mode: pixel'));
  const id2 = vm.num('WoWAIDB.chats[1].pendingId');
  nextSlot(vm, slot(`{ chat = "${chatId}", id = ${id2}, status = "done", text = "codex here", agent = "codex" }`));
  vm.run('STUB.now = STUB.now + 6; STUB.Tick()');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].history[#WoWAIDB.chats[1].history].agent'), 'codex');
  assert.ok(vm.evaluate('table.concat(STUB.prints, "\\n")').includes('[Codex · '));
  // Resend keeps the agent flag.
  vm.run('WoWAI.Send("again")');
  vm.run('WoWAI.Resend()');
  assert.equal(stripRecords(vm).find(r => r.text === 'again').flags, 'agent=codex;c');
  vm.run('SlashCmdList.WOWAI("cancel")');
  // A name the bridge did not list is refused; "default" goes back to the bridge's.
  vm.run('SlashCmdList.WOWAI("agent gemini")');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].agent'), 'codex');
  assert.ok(vm.evaluate('WoWAIDB.chats[1].history[#WoWAIDB.chats[1].history].text').includes('Unknown agent "gemini"'));
  vm.run('SlashCmdList.WOWAI("agent default")');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].agent'), '');
  assert.ok(vm.evaluate('WoWAIDB.chats[1].history[#WoWAIDB.chats[1].history].text').includes('agent reset to the bridge\'s default: Claude'));
  // The Agent... menu item opens a prompt prefilled with the chat's agent.
  vm.run('WoWAI.SetAgent("grok"); WoWAI.AgentPrompt()');
  assert.equal(vm.evaluate('STUB.popup.which'), 'WOWAI_AGENT');
  assert.equal(vm.evaluate('STUB.popup.data.agent'), 'grok');
  vm.run(`
    local dialog = { editBox = { GetText = function() return " codex " end } }
    StaticPopupDialogs.WOWAI_AGENT.OnAccept(dialog, STUB.popup.data)`);
  assert.equal(vm.evaluate('WoWAIDB.chats[1].agent'), 'codex');
  // A new chat inherits the agent, like the folder.
  vm.run('WoWAI.NewChat("Second")');
  assert.equal(vm.evaluate('WoWAIDB.chats[2].agent'), 'codex');
});

test('replies saved under the old "claude" role are read as assistant replies from Claude', () => {
  const vm = newVM();
  vm.run('WoWAIDB = { chats = { { id = "c1", name = "Old", cwd = "", history = { { role = "user", text = "q", id = 1, t = 1 }, { role = "claude", text = "a", id = 1, t = 2 } }, unread = 0, created = 1 } }, activeChat = "c1", settings = {} }');
  login(vm);
  assert.equal(vm.evaluate('WoWAIDB.chats[1].history[2].role'), 'assistant');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].history[2].agent'), 'claude');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].agent'), '');
  // Before the bridge has said which agent it runs, the label falls back to "AI".
  vm.run('WoWAI.Toggle(true)');
  assert.ok(vm.evaluate('table.concat(STUB.texts, "|")').includes('|Claude|'), 'the old reply is labelled Claude');
});

test('free text that starts with a command word is sent as a message; exact commands still run', () => {
  const vm = newVM();
  login(vm);
  connect(vm);
  const sent = text => !!stripRecords(vm).find(r => r.text === text);
  const last = () => vm.evaluate('WoWAIDB.chats[1].history[#WoWAIDB.chats[1].history].text');
  // "delete the unused imports" is a message, not /wow-ai delete; "cancel" alone is the command.
  vm.run('SlashCmdList.WOWAI("delete the unused imports")');
  assert.equal(vm.num('#WoWAIDB.chats'), 1, 'no chat deleted');
  assert.ok(sent('delete the unused imports'));
  vm.run('SlashCmdList.WOWAI("cancel")');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].pendingId'), null, 'cancel ran as a command');
  // "help me with this macro" is a message; "help" alone prints the help.
  vm.run('SlashCmdList.WOWAI("help me with this macro")');
  assert.ok(sent('help me with this macro'));
  vm.run('SlashCmdList.WOWAI("cancel")');
  vm.run('SlashCmdList.WOWAI("help")');
  assert.ok(last().includes('/wow-ai cd'));
  // One-word arguments keep their command; more words make it a message.
  vm.run('SlashCmdList.WOWAI("agent codex")');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].agent'), 'codex');
  vm.run('SlashCmdList.WOWAI("agent smith says hi")');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].agent'), 'codex');
  assert.ok(sent('agent smith says hi'));
  vm.run('SlashCmdList.WOWAI("cancel")');
  // Enumerated arguments: "context off" is the command, "context matters here" a message.
  vm.run('SlashCmdList.WOWAI("context off")');
  assert.equal(vm.evaluate('WoWAIDB.settings.context'), 'false');
  vm.run('SlashCmdList.WOWAI("context matters here")');
  assert.ok(sent('context matters here'));
  vm.run('SlashCmdList.WOWAI("cancel")');
  // "reset the counter" and "clear the cache" are messages; the transcript survives.
  vm.run('SlashCmdList.WOWAI("clear the cache")');
  assert.ok(sent('clear the cache'));
  assert.ok(vm.num('#WoWAIDB.chats[1].history') > 1, 'clear did not run');
  vm.run('SlashCmdList.WOWAI("cancel")');
  vm.run('SlashCmdList.WOWAI("reset the counter")');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].resetNext'), null);
  assert.ok(sent('reset the counter'));
  vm.run('SlashCmdList.WOWAI("cancel")');
  // A chat can still be picked by number or name; "chat with me about it" is a message.
  vm.run('SlashCmdList.WOWAI("new Realms")');
  vm.run('SlashCmdList.WOWAI("chat 1")');
  assert.equal(vm.evaluate('WoWAIDB.activeChat'), vm.evaluate('WoWAIDB.chats[1].id'));
  vm.run('SlashCmdList.WOWAI("chat realms")');
  assert.equal(vm.evaluate('WoWAIDB.activeChat'), vm.evaluate('WoWAIDB.chats[2].id'));
  vm.run('SlashCmdList.WOWAI("chat with me about it")');
  assert.ok(sent('chat with me about it'));
  // /ai alone toggles the window.
  vm.run('WoWAI.Toggle(false); SlashCmdList.WOWAI("")');
  assert.equal(vm.evaluate('WoWAIFrame.shown'), 'true');
});

test('/wow-ai reset marks the next message as a new session', () => {
  const vm = newVM();
  login(vm);
  connect(vm);
  vm.run('SlashCmdList.WOWAI("reset")');
  vm.run('WoWAI.Send("start over")');
  const rec = stripRecords(vm).find(r => r.text === 'start over');
  assert.equal(rec.flags, 'n;c');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].resetNext'), null);
});

test('game chat echo: the summary by default, the first lines without one, the whole reply with "echo full"', () => {
  const vm = newVM();
  login(vm);
  connect(vm);
  assert.equal(vm.evaluate('WoWAIDB.settings.echo'), 'summary', 'summary echo is the default');
  const chatId = vm.evaluate('WoWAIDB.chats[1].id');
  const prints = () => vm.evaluate('table.concat(STUB.prints, "\\n")');
  const reply = (text, summary) => {
    vm.run('STUB.prints = {}');
    vm.run('WoWAI.Send("do it")');
    const id = vm.num('WoWAIDB.chats[1].pendingId');
    const sum = summary === undefined ? '' : `, summary = "${summary}"`;
    nextSlot(vm, `{ now = time(), cwd = "", replies = { { chat = "${chatId}", id = ${id}, status = "done", text = "${text}", agent = "claude"${sum} } } }`);
    vm.run('STUB.now = STUB.now + 6; STUB.Tick()');
    assert.equal(vm.evaluate('WoWAIDB.chats[1].pendingId'), null);
  };

  // With a summary only the summary is printed; the window keeps the whole reply.
  reply('Long line one\\nLong line two\\nLong line three\\n\\nTL;DR: Renamed foo.\\nTests pass.', 'Renamed foo.\\nTests pass.');
  let out = prints();
  assert.ok(out.includes('[Claude · ') && out.includes('Renamed foo.') && out.includes('Tests pass.'), 'summary lines printed: ' + out);
  assert.ok(!out.includes('Long line one'), 'the body stays out of the game chat');
  assert.ok(out.includes('[open]'), 'the open link is there');
  assert.ok(vm.evaluate('WoWAIDB.chats[1].history[#WoWAIDB.chats[1].history].text').includes('Long line three'), 'the window has the full reply');

  // Without a summary: the first two lines, then a hint that there is more.
  reply('Line one\\nLine two\\nLine three\\nLine four');
  out = prints();
  assert.ok(out.includes('Line one') && out.includes('Line two'), 'first two lines: ' + out);
  assert.ok(!out.includes('Line three'), 'third line held back');
  assert.ok(out.includes('click [open]'), 'hint to open the window');

  // A short reply without a summary needs no hint.
  reply('Just this');
  out = prints();
  assert.ok(out.includes('Just this') && !out.includes('click [open] to read'), out);

  // "echo full" prints everything, as before.
  vm.run('SlashCmdList.WOWAI("echo full")');
  assert.equal(vm.evaluate('WoWAIDB.settings.echo'), 'full');
  reply('Line one\\nLine two\\nLine three\\n\\nTL;DR: Short.', 'Short.');
  out = prints();
  assert.ok(out.includes('Line one') && out.includes('Line three') && out.includes('TL;DR: Short.'), out);
  vm.run('SlashCmdList.WOWAI("echo summary")');
  assert.equal(vm.evaluate('WoWAIDB.settings.echo'), 'summary');
  vm.run('SlashCmdList.WOWAI("echo bogus")');
  assert.equal(vm.evaluate('WoWAIDB.settings.echo'), 'summary', 'an unknown mode is ignored');

  // An install that still had the old default saved moves to summary once; a mode picked on purpose stays.
  const vm2 = newVM();
  vm2.run('WoWAIDB = { settings = { echo = "full" } }');
  login(vm2);
  assert.equal(vm2.evaluate('WoWAIDB.settings.echo'), 'summary');
  const vm3 = newVM();
  vm3.run('WoWAIDB = { settings = { echo = "short" } }');
  login(vm3);
  assert.equal(vm3.evaluate('WoWAIDB.settings.echo'), 'short');
  const vm4 = newVM();
  vm4.run('WoWAIDB = { settings = { echo = "full", echoV2 = true } }');
  login(vm4);
  assert.equal(vm4.evaluate('WoWAIDB.settings.echo'), 'full');
});

test('a restore bundle addressed to this session adds the missing chats once', () => {
  const vm = newVM();
  login(vm);
  connect(vm);
  vm.run('WoWAI.Send("hi")');
  const chatId = vm.evaluate('WoWAIDB.chats[1].id');
  const id = vm.num('WoWAIDB.chats[1].pendingId');
  const token = vm.evaluate('WoWAIDB.session');
  const bundle = `restore = { token = "${token}", chats = { { id = "old1", name = "Old work", cwd = "C:\\\\old", messages = { { role = "user", id = 1, t = 1, text = "q" }, { role = "claude", id = 1, t = 2, text = "a" } } } } }`;
  nextSlot(vm, `{ now = time(), cwd = "", replies = { { chat = "${chatId}", id = ${id}, status = "done", text = "ok" } }, ${bundle} }`);
  vm.run('STUB.now = STUB.now + 6; STUB.Tick()');
  assert.equal(vm.num('#WoWAIDB.chats'), 2);
  assert.equal(vm.evaluate('WoWAIDB.chats[1].id'), 'old1');
  assert.equal(vm.num('#WoWAIDB.chats[1].history'), 2);
  // An older bridge's transcript says "claude"; it is read as an assistant reply from Claude.
  assert.equal(vm.evaluate('WoWAIDB.chats[1].history[2].role'), 'assistant');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].history[2].agent'), 'claude');
  assert.equal(vm.evaluate('WoWAIDB.restored'), 'true');
  // A second bundle with the same token is ignored.
  vm.run('WoWAI.Send("again")');
  const id2 = vm.num('WoWAIDB.chats[2].pendingId');
  nextSlot(vm, `{ now = time(), cwd = "", replies = { { chat = "${chatId}", id = ${id2}, status = "done", text = "ok" } }, ${bundle.replace('old1', 'old2')} }`);
  vm.run('STUB.now = STUB.now + 6; STUB.Tick()');
  assert.equal(vm.num('#WoWAIDB.chats'), 2);
});

test('chat management commands: new, chat, rename, delete, clear, copy', () => {
  const vm = newVM();
  login(vm);
  vm.run('SlashCmdList.WOWAI("new Realms")');
  assert.equal(vm.num('#WoWAIDB.chats'), 2);
  assert.equal(vm.evaluate('WoWAIDB.chats[2].name'), 'Realms');
  assert.equal(vm.evaluate('WoWAIDB.activeChat'), vm.evaluate('WoWAIDB.chats[2].id'));
  vm.run('SlashCmdList.WOWAI("chat 1")');
  assert.equal(vm.evaluate('WoWAIDB.activeChat'), vm.evaluate('WoWAIDB.chats[1].id'));
  vm.run('SlashCmdList.WOWAI("rename Stuff")');
  assert.equal(vm.evaluate('WoWAIDB.chats[1].name'), 'Stuff');
  vm.run('SlashCmdList.WOWAI("help")');
  assert.ok(vm.evaluate('WoWAIDB.chats[1].history[1].text').includes('/wow-ai cd'));
  vm.run('SlashCmdList.WOWAI("clear")');
  assert.equal(vm.num('#WoWAIDB.chats[1].history'), 0);
  vm.run('SlashCmdList.WOWAI("delete")');
  assert.equal(vm.num('#WoWAIDB.chats'), 1);
  assert.equal(vm.evaluate('WoWAIDB.chats[1].name'), 'Realms');
  // The copy box builds with a proper backdrop (the stub fails on SetBackdrop(nil)).
  vm.run('WoWAI.ShowCopy("some reply")');
  assert.equal(vm.evaluate('WoWAICopy.shown'), 'true');
  assert.equal(vm.evaluate('WoWAICopyBox.text'), 'some reply');
});

test('chat rows: right-click opens a menu that renames or sets the folder of that chat, the trash can asks before deleting', () => {
  const vm = newVM();
  login(vm);
  vm.run('SlashCmdList.WOWAI("new Realms")');
  const first = vm.evaluate('WoWAIDB.chats[1].id');
  const second = vm.evaluate('WoWAIDB.chats[2].id');
  assert.equal(vm.evaluate('WoWAIDB.activeChat'), second);
  // The menu opens for the row's chat, not the active one, and toggles closed on a second open.
  vm.run(`WoWAI.ShowChatMenu("${first}", WoWAIFrame)`);
  assert.equal(vm.evaluate('WoWAIChatMenu.shown'), 'true');
  assert.equal(vm.evaluate('WoWAIChatMenu.chatId'), first);
  assert.equal(vm.evaluate('WoWAIChatMenu.title.text'), 'Chat 1');
  vm.run(`WoWAI.ShowChatMenu("${first}", WoWAIFrame)`);
  assert.equal(vm.evaluate('WoWAIChatMenu.shown'), 'false');
  // Rename and Folder prompts target the chat they were opened for.
  vm.run(`WoWAI.RenamePrompt("${first}")`);
  assert.equal(vm.evaluate('STUB.popup.which'), 'WOWAI_RENAME');
  assert.equal(vm.evaluate('STUB.popup.data.id'), first);
  vm.run(`
    local dialog = { editBox = { GetText = function() return "Old stuff" end } }
    StaticPopupDialogs.WOWAI_RENAME.OnAccept(dialog, STUB.popup.data)`);
  assert.equal(vm.evaluate('WoWAIDB.chats[1].name'), 'Old stuff');
  assert.equal(vm.evaluate('WoWAIDB.chats[2].name'), 'Realms');
  vm.run(`WoWAI.FolderPrompt("${first}")`);
  assert.equal(vm.evaluate('STUB.popup.which'), 'WOWAI_FOLDER');
  assert.equal(vm.evaluate('STUB.popup.data.id'), first);
  // The X asks first: nothing happens until OK, then only that chat goes and the active one stays.
  vm.run(`WoWAI.ConfirmDelete("${first}")`);
  assert.equal(vm.evaluate('STUB.popup.which'), 'WOWAI_DELETE');
  assert.equal(vm.num('#WoWAIDB.chats'), 2);
  vm.run('StaticPopupDialogs.WOWAI_DELETE.OnAccept({}, STUB.popup.data)');
  assert.equal(vm.num('#WoWAIDB.chats'), 1);
  assert.equal(vm.evaluate('WoWAIDB.chats[1].id'), second);
  assert.equal(vm.evaluate('WoWAIDB.activeChat'), second);
  // Deleting the last chat clears it instead of removing it.
  vm.run(`WoWAI.ConfirmDelete("${second}")`);
  vm.run('StaticPopupDialogs.WOWAI_DELETE.OnAccept({}, STUB.popup.data)');
  assert.equal(vm.num('#WoWAIDB.chats'), 1);
  assert.equal(vm.evaluate('WoWAIDB.chats[1].name'), 'Chat 1');
});

test('minimize collapses to the mini bar and back; the mini bar X hides everything', () => {
  const vm = newVM();
  login(vm);
  vm.run('WoWAI.Toggle(true)');
  assert.equal(vm.evaluate('WoWAIFrame.shown'), 'true');
  vm.run('WoWAI.Minimize(true)');
  assert.equal(vm.evaluate('WoWAIFrame.shown'), 'false');
  assert.equal(vm.evaluate('WoWAIMini.shown'), 'true');
  assert.equal(vm.evaluate('WoWAIDB.settings.minimized'), 'true');
  vm.run('WoWAI.Minimize(false)');
  assert.equal(vm.evaluate('WoWAIFrame.shown'), 'true');
  assert.equal(vm.evaluate('WoWAIMini.shown'), 'false');
  vm.run('WoWAI.Toggle(false)');
  assert.equal(vm.evaluate('WoWAIFrame.shown'), 'false');
  assert.equal(vm.evaluate('WoWAIMini.shown'), 'false');
  assert.equal(vm.evaluate('WoWAIDB.settings.shown'), 'false');
});

test('reload mode writes the outbox for the bridge instead of drawing the strip', () => {
  const vm = newVM();
  login(vm);
  vm.run('SlashCmdList.WOWAI("mode reload")');
  vm.run('SlashCmdList.WOWAI("reset")');
  vm.run('WoWAI.Send("via reload", { "WebSearch", "Bash(git:*)" })');
  assert.equal(vm.evaluate('STUB.reloaded'), 'true');
  assert.equal(vm.evaluate('WoWAIDB.outbox.newSession'), 'true');
  assert.equal(vm.evaluate('WoWAIDB.outbox.text'), Buffer.from('via reload').toString('hex'));
  assert.equal(Buffer.from(vm.evaluate('WoWAIDB.outbox.allow'), 'hex').toString('utf8'), 'WebSearch\x1fBash(git:*)');
  assert.equal(decodeStrip(vm), null);
});

test('local voice settings retain Desktop, Orc and Goblin without reintroducing Lich',()=>{
 const vm=newVM();login(vm);connect(vm);vm.run('WoWAI.ShowVoiceSettings()');
 for(const label of ['Desktop','Orc','Goblin'])assert.equal(vm.evaluate('(function() for _,f in ipairs(STUB.frames) do if f.text=='+JSON.stringify(label)+' then return true end end return false end)()'),'true');
 assert.equal(vm.evaluate('(function() for _,f in ipairs(STUB.frames) do if f.text=="Lich" then return true end end return false end)()'),'false');
});

test('the minimized eye opens on click, stays minimized during drag, and sends no request',()=>{
 const vm=newVM();login(vm);connect(vm);vm.run('WoWAI.Minimize(true)');
 const records=stripRecords(vm).length;
 vm.run('WoWAIMini.scripts.OnDragStart(WoWAIMini);WoWAIMini.scripts.OnMouseUp(WoWAIMini,"LeftButton")');
 assert.equal(vm.evaluate('WoWAIMini.shown'),'true');
 vm.run('WoWAIMini.scripts.OnDragStop(WoWAIMini);STUB.RunTimers();WoWAIMini.scripts.OnMouseUp(WoWAIMini,"LeftButton")');
 assert.equal(vm.evaluate('WoWAIFrame.shown'),'true');assert.equal(vm.evaluate('WoWAIMini.shown'),'false');
 assert.equal(stripRecords(vm).length,records);
});
test('chat sidebar toggles without changing the draft or sending, and restores its saved preference',()=>{
 const vm=newVM();vm.run('WoWAIDB={settings={sidebarHidden=true}}');login(vm);connect(vm);
 vm.run('for _,f in ipairs(STUB.frames) do if f.text=="+ New chat" then SIDEBAR=f.parent end end');
 assert.equal(vm.evaluate('SIDEBAR.shown'),'false');assert.equal(vm.evaluate('WoWAISidebarToggle.text'),'>');
 vm.run('WoWAIInput:SetText("Keep my draft")');const before=stripRecords(vm);
 vm.run('WoWAISidebarToggle.scripts.OnClick()');
 assert.equal(vm.evaluate('SIDEBAR.shown'),'true');assert.equal(vm.evaluate('WoWAIDB.settings.sidebarHidden'),'false');
 vm.run('WoWAIChatMenu:Show();WoWAISidebarToggle.scripts.OnClick()');
 assert.equal(vm.evaluate('SIDEBAR.shown'),'false');assert.equal(vm.evaluate('WoWAIChatMenu.shown'),'false');
 assert.equal(vm.evaluate('WoWAIDB.settings.sidebarHidden'),'true');assert.equal(vm.evaluate('WoWAIInput.text'),'Keep my draft');assert.deepEqual(stripRecords(vm),before);
});
test('eye gaze is bounded and centered without changing the eye position',()=>{
 const vm=newVM();login(vm);vm.run('GX,GY=WoWAI.EyeGaze(0,0)');assert.equal(vm.num('GX'),0);assert.equal(vm.num('GY'),0);
 vm.run('GX,GY=WoWAI.EyeGaze(100000,-100000)');assert.ok(vm.num('GX')>0&&vm.num('GX')<=0.035);assert.ok(vm.num('GY')<0&&vm.num('GY')>=-0.026);
 vm.run('WoWAI.Minimize(true);EX,EY=WoWAIMini.x,WoWAIMini.y;for _,fn in ipairs(WoWAIMini.hooks.OnUpdate) do fn(WoWAIMini,0.04) end; for _,t in ipairs(WoWAIMini.textures) do if t.mask then IRIS=t end end');
 assert.ok(Math.abs(vm.num('IRIS.coords[1]')-0.225)<0.00001);assert.equal(vm.num('IRIS.coords[3]'),0.287);
 assert.equal(vm.evaluate('EX==WoWAIMini.x and EY==WoWAIMini.y'),'true');
});
test('prompt library categories scope search and clear unrelated previews without sending',()=>{
 const vm=newVM();login(vm);connect(vm);const before=stripRecords(vm);
 vm.run('WoWAI.ShowPromptLibrary();WoWAIPromptLibrary.categories[4].scripts.OnClick(WoWAIPromptLibrary.categories[4])');
 assert.equal(vm.evaluate('WoWAIPromptLibrary.category'),'Gold & farming');
 assert.equal(vm.evaluate('WoWAIPromptLibrary.count.text'),'5 prompts - page 1 / 1');
 vm.run('WoWAIPromptLibrary.rows[1].scripts.OnClick(WoWAIPromptLibrary.rows[1]);WoWAIPromptLibrary.categories[3].scripts.OnClick(WoWAIPromptLibrary.categories[3])');
 assert.equal(vm.evaluate('WoWAIPromptLibrary.selected'),null);
 vm.run('WoWAIPromptSearch:SetText("opportunity lab");WoWAIPromptSearch.scripts.OnTextChanged()');
 assert.equal(vm.evaluate('WoWAIPromptLibrary.count.text'),'0 prompts - page 1 / 1');
 vm.run('WoWAIPromptLibrary.categories[1].scripts.OnClick(WoWAIPromptLibrary.categories[1])');
 assert.equal(vm.evaluate('WoWAIPromptLibrary.count.text'),'1 prompts - page 1 / 1');
 assert.deepEqual(stripRecords(vm),before);
});
test('prompt library browses locally, previews full text and appends without sending',()=>{
 const vm=newVM();login(vm);connect(vm);const before=stripRecords(vm);
 vm.run('WoWAI.ShowPromptLibrary()');
 assert.equal(vm.num('#WoWAI.PromptLibrary'),28);
 assert.equal(vm.evaluate('WoWAIPromptLibrary.count.text'),'28 prompts - page 1 / 5');
 vm.run('WoWAIPromptLibrary.next.scripts.OnClick()');assert.equal(vm.evaluate('WoWAIPromptLibrary.rows[1].prompt.title'),'Should I replace this item?');
 vm.run('WoWAIPromptSearch:SetText("opportunity lab");WoWAIPromptSearch.scripts.OnTextChanged()');
 assert.equal(vm.evaluate('WoWAIPromptLibrary.count.text'),'1 prompts - page 1 / 1');
 vm.run('WoWAIPromptLibrary.rows[1].scripts.OnClick(WoWAIPromptLibrary.rows[1])');
 assert.equal(vm.evaluate('WoWAIPromptLibrary.body.text==WoWAIPromptLibrary.selected.text'),'true');
 assert.ok(vm.evaluate('WoWAIPromptLibrary.body.text').includes('MY REQUEST'));
 assert.deepEqual(stripRecords(vm),before);
 vm.run('WoWAIInput:SetText("My existing context");WoWAIPromptLibrary.use.scripts.OnClick()');
 assert.ok(vm.evaluate('WoWAIInput.text').startsWith('My existing context\n\n'));
 assert.ok(vm.evaluate('WoWAIInput.text').includes('Run an opportunity lab'));
 assert.equal(vm.evaluate('WoWAIPromptLibrary.shown'),'false');
 assert.equal(vm.evaluate('WoWAIDB.chats[1].pendingId'),null);assert.deepEqual(stripRecords(vm),before);
 vm.run('WoWAI.ShowPromptLibrary();WoWAIPromptSearch:SetText("no-such-prompt-12345");WoWAIPromptSearch.scripts.OnTextChanged()');
 assert.equal(vm.evaluate('WoWAIPromptLibrary.use.enabled'),'false');assert.equal(vm.evaluate('WoWAIPromptLibrary.rows[1].shown'),'false');
});
