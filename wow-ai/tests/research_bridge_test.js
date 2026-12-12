'use strict';
const test=require('node:test'),assert=require('node:assert/strict'),fs=require('fs'),path=require('path');
const {bridgeFixture}=require('./bridge-fixture');
test('AGY denied research is delivered as an error even when its CLI exits successfully',()=>{
 const {root,cfg,configFile,run}=bridgeFixture();
 const fake=path.join(root,'fake-agy.js');
 fs.writeFileSync(fake,`const fs=require('fs');fs.writeFileSync(process.argv[process.argv.indexOf('--log-file')+1],'Print mode: soft-denying tool confirmation "CallMcpTool" at step 2');process.stdout.write(JSON.stringify({event:'result',result:{status:'SUCCESS',response:'I will check the evidence.'}}));`);
 Object.assign(cfg,{agent:'agy',agents:{agy:{path:fake,permissionMode:'default'}},primerFile:''});
 fs.writeFileSync(configFile,JSON.stringify(cfg));
 const child=run('--inject','Read-only report');
 assert.equal(child.status,1,child.stderr+child.stdout);
 const inbox=fs.readFileSync(cfg.inboxFile,'utf8');assert.match(inbox,/status = "error"/);assert.match(inbox,/required approval/);assert.match(inbox,/Incomplete response/);
 assert.ok(!fs.readdirSync(path.join(root,'tmp')).some(name=>name.endsWith('.agy.log')));
});
test('bridge preserves a long answer and full tool result through a real subprocess and fake addon slots',()=>{
 const {root,cfg,configFile,run}=bridgeFixture({slots:3});
 cfg.agent='codex';cfg.primerFile='';
 const fake=path.join(root,'fake-agent.js');cfg.agents={codex:{path:fake,permissionMode:'default'}};
 const answer='🌿 é 中文 Readable herb research.\n'.repeat(300)+'ANSWER COMPLETE END\nhttps://example.org/evidence';
 const result='Drop-source result.\n'.repeat(1000)+'RESULT COMPLETE END';
 const events=[{type:'thread.started',thread_id:'fake-session'},
  {type:'item.started',item:{type:'mcp_tool_call',id:'tool',server:'goblin_eye',tool:'get_item_market_context',arguments:{item_id:4306}}},
  {type:'item.completed',item:{type:'mcp_tool_call',id:'tool',server:'goblin_eye',tool:'get_item_market_context',status:'completed',result:{content:[{type:'text',text:result}]}}},
  {type:'item.completed',item:{type:'agent_message',id:'final',text:answer+'\n\nTL;DR:\nChecked the evidence.'}},{type:'turn.completed'}];
 fs.writeFileSync(fake,'process.stdin.resume(); process.stdin.on("end",()=>{ const bytes=Buffer.from('+JSON.stringify(events.map(e=>JSON.stringify(e)).join('\n')+'\n')+'); const split=bytes.indexOf(Buffer.from("🌿"))+2; process.stdout.write(bytes.subarray(0,split)); setTimeout(()=>process.stdout.write(bytes.subarray(split)),10); });');
 fs.writeFileSync(configFile,JSON.stringify(cfg));
 const hex=s=>Buffer.from(s).toString('hex');
 fs.writeFileSync(cfg.savedVariablesFile,`WoWAIDB = { ["outbox"] = { ["id"] = 1, ["chat"] = "c1", ["session"] = "game", ["text"] = "${hex('Check herbs')}", ["cwd"] = "${hex(root)}", ["agent"] = "codex" } }`);
 const child=run('--once');
 assert.equal(child.status,0,child.stderr+'\n'+child.stdout);
 const transcripts=JSON.parse(fs.readFileSync(path.join(root,'transcripts.json'),'utf8'));
 const reply=transcripts.chats.c1.messages.at(-1);
 assert.equal(reply.text,answer+'\n\nTL;DR:\nChecked the evidence.');assert.equal(reply.research.total,1);
 const archive=JSON.parse(fs.readFileSync(reply.research.archive,'utf8'));
 assert.ok(archive.calls[0].result.includes('RESULT COMPLETE END'));
 assert.ok(reply.research.calls[0].result.includes('Showing 12000'));
 for(let i=1;i<=cfg.slots;i++){
  const slot=fs.readFileSync(path.join(cfg.addonDir,'WoWAI_S00'+i,'Inbox.lua'),'utf8');
  assert.ok(slot.includes('ANSWER COMPLETE END'));assert.ok(slot.includes('get_item_market_context'));assert.ok(slot.includes('https://example.org/evidence'));
 }
});
