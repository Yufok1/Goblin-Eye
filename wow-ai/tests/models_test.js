'use strict';
const test=require('node:test'),assert=require('node:assert/strict'),fs=require('fs'),path=require('path');
const M=require('../bridge/models'),P=require('../bridge/protocol'),A=require('../bridge/agents');
const r=id=>M.row({id,name:'Name '+id,variants:['low','high'],efforts:['low','high']});
test('background retries a timed-out Kilo promptly without refreshing healthy providers',async()=>{
 let now=0;const calls={};
 const c=new M.ModelCatalog({config:{backgroundModelDiscovery:true},defaultAgent:'kilo',now:()=>now,loader:async id=>{calls[id]=(calls[id]||0)+1;if(id==='kilo'&&calls[id]===1)throw Error('Model discovery timed out.');return [r(id+'/model')];}});
 await c.refreshBackground();assert.equal(c.wire().find(v=>v.agent==='kilo').status,'error');
 now=29999;await c.refreshBackground();assert.equal(calls.kilo,1);
 now=30000;await c.refreshBackground();assert.equal(calls.kilo,2);assert.equal(calls.codex,1);
 assert.equal(c.wire().find(v=>v.agent==='kilo').status,'ready');
});
test('background catalogs deliver every model, share caches, and retain data on refresh failure',async()=>{
 let now=0,fail=false,calls=0;
 const items=Array.from({length:27},(_,i)=>r('model'+i));
 const c=new M.ModelCatalog({config:{backgroundModelDiscovery:true},defaultAgent:'kilo',now:()=>now,loader:async()=>{calls++;if(fail)throw Error('offline');return items;}});
 await c.refreshBackground();
 const firstCalls=calls;
 const view=c.wire().find(v=>v.agent==='kilo');
 assert.equal(view.complete,true);assert.equal(view.chat,'');assert.equal(view.items.length,27);
 assert.match(P.luaTable('Data',[],{catalogs:c.wire()}),/complete = true/);
 await c.refreshBackground();assert.equal(calls,firstCalls);
 now=300001;fail=true;await c.refreshBackground();
 const stale=c.wire().find(v=>v.agent==='kilo');assert.equal(stale.status,'ready');assert.equal(stale.items.length,27);assert.equal(stale.error,'offline');assert.equal(stale.fetched_at,0);
});
test('Windows catalog probing requires opt-in and disabled refresh never starts a CLI',async()=>{
 assert.equal(M.backgroundDiscoveryEnabled({},'win32'),false);
 assert.equal(M.backgroundDiscoveryEnabled({backgroundModelDiscovery:true},'win32'),true);
 assert.equal(M.backgroundDiscoveryEnabled({},'linux'),true);
 assert.equal(M.backgroundDiscoveryEnabled({backgroundModelDiscovery:false},'linux'),false);
 let now=0,calls=0;
 const c=new M.ModelCatalog({config:{backgroundModelDiscovery:false},defaultAgent:'kilo',now:()=>now,loader:async()=>{calls++;return [r('saved-model')];}});
 await c.refreshBackground();now=600001;await c.refreshBackground();
 assert.equal(calls,0,'startup and idle timer refreshes must not invoke any CLI');
 await c.request({chat:'explicit',id:1,text:'{}'});
 assert.equal(calls,1,'explicit model requests remain available');
 now+=600001;await c.refreshBackground();
 assert.equal(calls,1,'an expired catalog cannot restart idle CLI probes');
 assert.equal(c.wire()[0].items[0].id,'saved-model');
});

test('Kilo verbose catalog parses real pretty metadata and drops non-tool models',()=>{
 const text='kilo/orc\n'+JSON.stringify({name:'Orc',capabilities:{toolcall:true},isFree:true,cost:{input:0,output:0},variants:{low:{},high:{}}},null,2)+'\nkilo/no-tools\n'+JSON.stringify({capabilities:{toolcall:false}},null,2);
 const rows=M.parseModels('kilo',text);assert.equal(rows.length,1);assert.equal(rows[0].id,'kilo/orc');assert.deepEqual(rows[0].variants,['low','high']);assert.equal(rows[0].free,true);assert.equal(rows[0].priced,true);
 assert.equal(M.parseModels('agy','gemini-new\tGemini New\nrandom banner\n').length,1);
 assert.deepEqual(M.parseModels('grok','Default model: grok-4.6\n\nAvailable models:\n  * grok-4.6 (default)\n  - grok-4.5\n').map(m=>m.id),['grok-4.6','grok-4.5']);
});
test('manual refresh publishes every model for the selected provider with background discovery disabled',async()=>{
 const items=Array.from({length:27},(_,i)=>r('model'+i));
 const calls=[];
 const c=new M.ModelCatalog({config:{backgroundModelDiscovery:false},defaultAgent:'codex',loader:async(id,cfg,opts)=>{
  calls.push([id,opts.refresh]);
  if(calls.length===2)throw Error('Provider offline');
  return items;
 }});
 const text=JSON.stringify({agent:'agy',refresh:true,complete:true});
 await c.refreshBackground();
 await c.request({chat:'c',id:1,text});
 const provider=()=>c.wire().find(v=>v.complete);
 assert.deepEqual(calls,[['agy',true]]);
 assert.equal(provider().agent,'agy');assert.equal(provider().items.length,27);
 assert.equal(c.wire().find(v=>v.chat==='c').request_id,1);
 await c.request({chat:'c',id:2,text});
 assert.deepEqual(calls,[['agy',true],['agy',true]]);
 assert.equal(provider().status,'ready');assert.equal(provider().items.length,27);
 assert.equal(provider().error,'Provider offline');
 assert.equal(c.wire().find(v=>v.chat==='c').status,'error');
});
test('IDs cannot become flags or wire controls',()=>{
 for(const id of ['--auto','a;b','two words','x\nfoo','x|y',''])assert.equal(M.validId(id),false);
 for(const id of ['kilo/~vendor/new-model:free','claude-new[1m]','gpt-new'])assert.equal(M.validId(id),true);
 assert.throws(()=>M.parseOptions('{bad'));assert.throws(()=>M.parseOptions({model:'--auto'}));
});
test('catalog cache coalesces concurrent discovery, paginates, searches and refreshes',async()=>{
 let calls=0;const items=Array.from({length:23},(_,i)=>({...r('m'+String(i).padStart(2,'0')),free:i%2===0}));
 const c=new M.ModelCatalog({config:{agents:{kilo:{model:'m00',researchOnly:true}}},defaultAgent:'kilo',loader:async()=>{calls++;return items;}});
 await Promise.all([c.request({chat:'one',id:1,text:'{}'}),c.request({chat:'two',id:2,text:'{}'})]);assert.equal(calls,1);assert.equal(c.wire()[0].items.length,10);assert.equal(c.wire()[0].pages,3);
 await c.request({chat:'one',id:3,text:JSON.stringify({page:3,selected:'m02'})});assert.equal(c.wire()[0].items.length,3);assert.equal(c.wire()[0].selected.id,'m02');
 await c.request({chat:'one',id:4,text:JSON.stringify({query:'m02'})});assert.equal(c.wire()[0].total,1);
 await c.request({chat:'one',id:5,text:JSON.stringify({free:true,refresh:true})});assert.equal(calls,2);assert.equal(c.wire()[0].total,12);
});
test('late results from a previous agent cannot replace the current view',async()=>{
 let finish;const c=new M.ModelCatalog({config:{},defaultAgent:'kilo',loader:id=>id==='kilo'?new Promise(r=>finish=r):Promise.resolve([r('new')])});
 const old=c.request({chat:'one',id:1,text:'{}'});await c.request({chat:'one',id:2,text:'{"agent":"agy"}'});finish([r('old')]);await old;assert.equal(c.wire()[0].agent,'agy');assert.equal(c.wire()[0].items[0].id,'new');
});
test('discovery failure remains a control error, with configured fallback metadata',async()=>{
 const c=new M.ModelCatalog({config:{agents:{grok:{model:'my-model'}}},defaultAgent:'grok',loader:async()=>{throw Error('No discovery');}});await c.request({chat:'one',id:1,text:'{}'});assert.equal(c.wire()[0].status,'error');assert.equal(c.wire()[0].default_model,'my-model');assert.equal(c.wire()[0].can_restrict,false);
});
test('per-chat model, variant and effort arguments leave global config intact',()=>{
 const base={model:'old',permissionMode:'default',variant:'old'},entry={items:[r('new')]};
 const kilo=M.applyOptions(base,'kilo',{model:'new',variant:'high'},entry);assert.equal(kilo.model,'new');assert.equal(base.model,'old');assert.ok(A.AGENTS.kilo.args({cfg:kilo,cwd:'.'}).includes('high'));
 const codex=M.applyOptions(base,'codex',{model:'new',effort:'low',restrict:true},entry);assert.equal(codex.permissionMode,'default');assert.ok(A.AGENTS.codex.args({cfg:codex,cwd:'.'}).includes('model_reasoning_effort="low"'));
 const claude=M.applyOptions(base,'claude',{model:'new',effort:'high',restrict:true},entry);assert.equal(claude.permissionMode,'plan');assert.ok(A.AGENTS.claude.args({cfg:claude}).includes('--effort'));
 assert.throws(()=>M.applyOptions(base,'kilo',{model:'new',variant:'unsupported'},entry));assert.throws(()=>M.applyOptions(base,'grok',{restrict:true},entry));
 assert.equal(M.applyOptions({...base,researchOnly:true},'kilo',{}).researchOnly,true);
 assert.deepEqual(M.applyOptions({...base,extraArgs:['--model','old','--other']},'kilo',{model:'new'},entry).extraArgs,['--other']);
 assert.throws(()=>M.applyOptions({...base,extraArgs:['--auto']},'kilo',{restrict:true},entry));
});
test('both transports preserve per-chat settings and catalog requests',()=>{
 const opts=JSON.stringify({model:'kilo/new',variant:'low',restrict:true}),hex=Buffer.from(opts).toString('hex');
 const job=P.jobsFromStrip(1,['s','c','1','','agent=kilo;opts='+hex,'Name','hello'].join('\x1f'))[0];assert.equal(job.options,opts);
 assert.equal(P.jobsFromStrip(2,['s','c','2','','models','Name','{}'].join('\x1f'))[0].models,true);
 const sv=P.parseOutbox(`WoWAIDB={ ["outbox"]={ ["id"]=2,["models"]=true,["options"]="${hex}",["text"]="7b7d" } }`);assert.equal(sv.models,true);assert.equal(sv.options,opts);
 const lua=P.luaTable('Data',[],{catalogs:[{chat:'c',agent:'kilo',items:[r('new')],selected:r('new'),status:'ready'}],controlAcks:[{session:'s',id:1}],speech:{profile:'goblin',phase:'Loading voice model',neuralAvailable:true}});
 assert.ok(lua.includes('model_catalogs ='));assert.ok(lua.includes('control_acks ='));assert.ok(lua.includes('profile = "goblin"'));assert.ok(lua.includes('phase = "Loading voice model"'));
});
const {bridgeFixture}=require('./bridge-fixture');
test('real bridge catalog control does not launch an agent or write a transcript',()=>{
 const {root,cfg,configFile,run}=bridgeFixture();
 const fake=path.join(root,'fake-model-cli.js');fs.writeFileSync(fake,`if(process.argv.includes('models')){ console.log('new-model\\tNew model'); }else{require('fs').writeFileSync(${JSON.stringify(path.join(root,'AGENT-RAN'))},'bad');}`);
 const before=JSON.stringify({...cfg,agent:'agy',agents:{agy:{path:fake,model:'old'}}});
 fs.writeFileSync(configFile,before);
 const payload=Buffer.from(JSON.stringify({agent:'agy',refresh:true,complete:true})).toString('hex');
 fs.writeFileSync(cfg.savedVariablesFile,`WoWAIDB={ ["outbox"]={ ["id"]=1,["chat"]="c",["session"]="s",["models"]=true,["text"]="${payload}" } }`);
 const child=run('--once');assert.equal(child.status,0,child.stderr+child.stdout);
 const inbox=fs.readFileSync(cfg.inboxFile,'utf8');
 assert.match(inbox,/complete = true[^\n]*New model/);
 assert.equal(fs.existsSync(path.join(root,'AGENT-RAN')),false);assert.equal(fs.existsSync(path.join(root,'transcripts.json')),false);assert.equal(fs.readFileSync(path.join(root,'config.json'),'utf8'),before);
});
test('real bridge reports a Codex timeout with its configured time limit',()=>{
 const {root,cfg,configFile,run}=bridgeFixture();
 const fake=path.join(root,'fake-codex.js');
 fs.writeFileSync(fake,'setInterval(()=>{},1000);');
 fs.writeFileSync(configFile,JSON.stringify({...cfg,agent:'codex',timeoutMs:2000,agents:{codex:{path:fake}}}));
 const child=run('--inject','fixture');
 assert.equal(child.status,1,child.stderr+child.stdout);
 assert.match(fs.readFileSync(cfg.inboxFile,'utf8'),/The bridge timed out after 2 seconds waiting for a final reply from Codex/);
});
