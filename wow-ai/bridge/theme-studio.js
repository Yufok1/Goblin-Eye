'use strict';
const fs=require('node:fs'), path=require('node:path'), crypto=require('node:crypto');
const S=require('./theme-schema'),Saved=require('./theme-saved');
const {acquire}=require('./instance-lock');
const Files=require('./fs-retry');
const PREFIX='-- Goblin Eye Theme Studio v1 ';
const scopes=Object.keys(S.surfaces);
const targets=scope=>scope==='all'?scopes:[scope];
const same=(a,b)=>JSON.stringify(a)===JSON.stringify(b);
const base=()=>({revision:0,label:'Original UI',styles:{},locks:{},dials:{},positions:{},layout:null});
function lua(v){
  if(v===null)return 'nil';
  if(typeof v==='string')return '"'+[...Buffer.from(v)].map(n=>n===34||n===92||n<32||n>126?'\\'+String(n).padStart(3,'0'):String.fromCharCode(n)).join('')+'"';
  if(typeof v!=='object')return String(v);
  const items=Array.isArray(v)?v.map(lua):Object.entries(v).map(([k,val])=>'['+lua(k)+']='+lua(val));
  return '{'+items.join(',')+'}';
}
function addonFolder(cfg){
  if(!cfg.addonDir)throw Error('WoWAI setup has no addon directory');
  return path.resolve(cfg.addonDir,'GoblinEyeThemes');
}
function installed(cfg){
  return !!cfg.addonDir&&fs.existsSync(path.join(addonFolder(cfg),'GoblinEyeThemes.toc'));
}
function themeFile(cfg){
  const dir=addonFolder(cfg);
  if(!installed(cfg))throw Error('Install Goblin Eye Theme Studio with Setup-WoWAI first');
  if(fs.lstatSync(dir).isSymbolicLink())throw Error('Theme addon directory is a link');
  const file=path.join(dir,'Published.lua');
  if(fs.lstatSync(file).isSymbolicLink())throw Error('Theme profile file is a link');
  return file;
}
function read(file){
  const fd=fs.openSync(file,'r');
  let src;
  try{
    if(fs.fstatSync(fd).size>8*1024*1024)throw Error('Published theme exceeds the load limit');
    src=fs.readFileSync(fd,'utf8');
  }finally{fs.closeSync(fd);}
  const line=src.split('\n',1)[0].trimEnd();
  if(line==='-- Goblin Eye Theme Studio empty profile')return [base()];
  if(!line.startsWith(PREFIX))throw Error('Unrecognized theme file; existing file preserved');
  const history=JSON.parse(Buffer.from(line.slice(PREFIX.length),'base64').toString('utf8'));
  if(!Array.isArray(history)||!history.length||!Number.isSafeInteger(history.at(-1).revision))
    throw Error('Invalid theme history');
  return history;
}
function assetCatalog(dir){
  const out={...S.assets};
  const art=path.join(dir,'Art');
  if(!fs.existsSync(art)||fs.lstatSync(art).isSymbolicLink())return out;
  for(const entry of fs.readdirSync(art,{withFileTypes:true})){
    if(!entry.isFile()||!/^([a-z][a-z0-9_]{0,31})\.tga$/.test(entry.name))continue;
    const id=entry.name.slice(0,-4);
    if(!Object.hasOwn(out,id))out[id]='Interface/AddOns/GoblinEyeThemes/Art/'+id;
  }
  return out;
}
function resolved(state,scope){return {...S.defaults,...state.styles[scope]};}
// Publish immutable, validated art under a single package-owned directory.
function importArt(cfg,id,bytes){
  if(!/^[a-z][a-z0-9_]{0,19}$/.test(id))throw Error('Use a lowercase asset name of up to 20 characters');
  if(!Buffer.isBuffer(bytes)||bytes.length<22||bytes.length>4*1024*1024+18)throw Error('Invalid texture length');
  const w=bytes.readUInt16LE(12),h=bytes.readUInt16LE(14);
  const power=n=>n>0&&n<=1024&&(n&(n-1))===0;
  if(bytes[0]!==0||bytes[1]!==0||bytes[2]!==2||bytes[16]!==32||!power(w)||!power(h)||bytes.length!==18+w*h*4)
    throw Error('Use an uncompressed 32-bit TGA with power-of-two sides up to 1024');
  const asset=id+'_'+crypto.createHash('sha256').update(bytes).digest('hex').slice(0,10);
  const dir=path.join(path.dirname(themeFile(cfg)),'Art');
  if(!fs.statSync(dir).isDirectory()||fs.lstatSync(dir).isSymbolicLink())throw Error('Invalid asset directory');
  const target=path.join(dir,asset+'.tga');
  if(fs.existsSync(target)){
    if(fs.lstatSync(target).isSymbolicLink()||!fs.readFileSync(target).equals(bytes))throw Error('Asset name collision');
  }else{
    const tmp=target+'.'+crypto.randomUUID()+'.tmp';
    try{fs.writeFileSync(tmp,bytes,{flag:'wx'});Files.renameSync(tmp,target);}finally{fs.rmSync(tmp,{force:true});}
  }
  return {asset,width:w,height:h,activation:'Restart the client to discover new art, then use this asset ID.'};
}
// The player's in-game edits that no revision includes yet.
function pendingTweaks(cfg,state){
  const saved=Saved.readTweaks(cfg);
  return {entries:saved.entries.filter(e=>e.seq>(state.adopted||0)),error:saved.error};
}
function capabilities(cfg){
  const f=themeFile(cfg),history=read(f),state=history.at(-1),tweaks=pendingTweaks(cfg,state);
  return {schema:1,windows:S.surfaces,assets:Object.keys(assetCatalog(path.dirname(f))),
    defaults:S.defaults,current:state,history:history.map(({revision,label})=>({revision,label})),command:S.change,
    inGame:{pending:tweaks.entries.map(({seq,...e})=>e),unreadable:tweaks.error,
      note:'Edits the player made in the in-game editor, as of their last /reload. The next publish includes them first, as their own revision.'}};
}
function checkAsset(assets,k,v){
  if(k==='material'&&!Object.hasOwn(assets,v))throw Error('Unknown material '+v);
  if(k==='layers')for(const l of v)if(l.shape==='art'&&(!l.asset||!Object.hasOwn(assets,l.asset)))throw Error('Unknown art asset '+l.asset);
}
function setField(state,scope,k,v){
  if(same(v,S.defaults[k])){
    if(state.styles[scope]){delete state.styles[scope][k];if(!Object.keys(state.styles[scope]).length)delete state.styles[scope];}
  }else (state.styles[scope]??={})[k]=structuredClone(v);
}
// Fold the player's edits into a revision. They are the player's own choices,
// so the player's AI locks do not block them. An edit that no longer fits
// (an unknown asset, a removed dial) is skipped and reported.
function bake(state,pending,assets){
  const skipped=[];let applied=0;
  for(const e of pending){
    try{
      if(e.kind==='field'){
        S.validate(e.value,S.fields[e.field],e.scope+'.'+e.field);
        checkAsset(assets,e.field,e.value);
        setField(state,e.scope,e.field,e.value);
      }else if(e.kind==='lock'){
        if(typeof e.value!=='boolean')throw Error(e.scope+'.'+e.field+' lock is not true or false');
        const locks=new Set(state.locks[e.scope]||[]);
        if(e.value)locks.add(e.field);else locks.delete(e.field);
        if(locks.size)state.locks[e.scope]=[...locks].sort();else delete state.locks[e.scope];
      }else{
        if(!Object.hasOwn(state.dials,e.dial))throw Error('Dial '+e.dial+' no longer exists');
        S.validate(e.value,{type:'number',minimum:0,maximum:1},'dial '+e.dial);
        (state.positions??={})[e.dial]=e.value;
      }
      applied++;
    }catch(err){skipped.push(err.message);}
  }
  state.adopted=Math.max(state.adopted||0,...pending.map(e=>e.seq));
  return {applied,skipped};
}
const resolvedStyles=state=>Object.fromEntries(scopes.filter(s=>state.styles[s]).map(s=>[s,resolved(state,s)]));
// What the addon loads: the current revision in full, plus recent revisions
// so the in-game editor can restore a window from one of them.
function snapshot(history,assets){
  const state=history.at(-1);
  return {revision:state.revision,label:state.label,adopted:state.adopted||0,assets,windows:S.surfaces,
    styles:resolvedStyles(state),locks:state.locks,dials:state.dials,positions:state.positions||{},layout:state.layout,
    past:history.slice(-9,-1).reverse().map(h=>({revision:h.revision,label:h.label,styles:resolvedStyles(h)}))};
}
function publish(f,history,assets){
  // Cap file growth even for designs with many independent surface layers.
  while(history.length>20||(history.length>2&&JSON.stringify(history).length>1200000))history.shift();
  const body=PREFIX+Buffer.from(JSON.stringify(history)).toString('base64')+'\nGoblinEyePublishedTheme='+lua(snapshot(history,assets))+'\n';
  if(Buffer.byteLength(body)>8*1024*1024)throw Error('Theme exceeds the publication size limit');
  const tmp=f+'.'+crypto.randomUUID()+'.tmp';
  try{fs.writeFileSync(tmp,body,{flag:'wx'});Files.renameSync(tmp,f);}finally{fs.rmSync(tmp,{force:true});}
}
function apply(cfg,cmd){
  S.validate(cmd,S.change);
  const f=themeFile(cfg),release=acquire(f+'.lock');
  try{
    const history=read(f),prev=history.at(-1);
    if(cmd.baseRevision!==prev.revision)throw Error('Stale theme revision. Current revision is '+prev.revision);
    const assets=assetCatalog(path.dirname(f)),tweaks=pendingTweaks(cfg,prev);
    let top=prev,baked=null;
    if(tweaks.entries.length){
      const mine=structuredClone(prev);
      baked=bake(mine,tweaks.entries,assets);
      mine.revision=prev.revision+1;mine.label='Your in-game edits';
      history.push(mine);top=mine;
      baked.revision=mine.revision;
    }
    const state=structuredClone(top),skipped=new Set();
    const write=(scope,k,v)=>{
      if(state.locks[scope]?.includes(k)){skipped.add(scope+'.'+k);return;}
      checkAsset(assets,k,v);
      setField(state,scope,k,v);
    };
    if(cmd.restore){
      const from=history.find(x=>x.revision===cmd.restore.revision);
      if(!from)throw Error('Revision no longer available');
      if(!cmd.restore.scopes.length)throw Error('Choose windows to restore');
      for(const selection of cmd.restore.scopes)for(const scope of targets(selection))
        for(const [k,v] of Object.entries(resolved(from,scope)))write(scope,k,v);
      if(cmd.restore.scopes.includes('all')){state.dials=structuredClone(from.dials);
        state.positions=structuredClone(from.positions||{});state.layout=structuredClone(from.layout);}
    }
    for(const edit of cmd.edits||[])for(const scope of targets(edit.scope)){
      let locks=new Set(state.locks[scope]||[]);
      for(const k of edit.unlock||[])locks.delete(k);
      state.locks[scope]=[...locks];
      for(const [k,v] of Object.entries(edit.set||{}))write(scope,k,v);
      for(const k of edit.lock||[])locks.add(k);
      if(locks.size)state.locks[scope]=[...locks].sort();else delete state.locks[scope];
    }
    for(const {id,bindings} of cmd.defineDials||[]){
      if(!bindings.length||Object.hasOwn(Object.prototype,id))throw Error('Invalid dial');
      for(const b of bindings){S.validate(b.low,S.fields[b.field]);S.validate(b.high,S.fields[b.field]);}
      state.dials[id]=bindings;
    }
    if(Object.keys(state.dials).length>24)throw Error('Maximum of 24 authored controls');
    if(cmd.turn){
      const bindings=state.dials[cmd.turn.id];
      if(!Object.hasOwn(state.dials,cmd.turn.id))throw Error('Unknown dial '+cmd.turn.id);
      for(const {scope,field,low,high} of bindings)for(const s of targets(scope))
        write(s,field,Number((low+(high-low)*cmd.turn.value).toFixed(3)));
      // Where the dial sits now, so "halfway back" has a starting point.
      (state.positions??={})[cmd.turn.id]=cmd.turn.value;
    }
    if(Object.hasOwn(cmd,'layout'))state.layout=cmd.layout;
    const changed=scopes.filter(s=>!same(state.styles[s],top.styles[s])||!same(state.locks[s],top.locks[s]));
    const ownChange=!same(top,state);
    if(!ownChange&&!baked)return {revision:prev.revision,changed:[],locked:[...skipped],published:false,tweaks:null,unreadable:tweaks.error};
    if(ownChange){state.revision=top.revision+1;state.label=cmd.label;history.push(state);}
    publish(f,history,assets);
    const current=history.at(-1);
    return {revision:current.revision,changed:ownChange?changed:[],locked:[...skipped],published:true,
      layout:current.layout,tweaks:baked,unreadable:tweaks.error};
  }finally{release();}
}
function guidance(cfg,detail){
  if(!installed(cfg))return '';
  try{
    const c=capabilities(cfg),state=c.current;
    const example={baseRevision:state.revision,label:'Violet trim',edits:[{scope:'menu',set:{enabled:true,trim:'#9867D2'}}]};
    const message=['Theme Studio is installed. For an explicitly requested UI design change, output exactly one fenced wowtheme JSON object. Describe intended changes; the bridge reports publication. Player applies via /reload. Explain or brainstorm without a block when appropriate.',
      'Example '+JSON.stringify(example)+'. Never emit Lua. Enable surfaces to show artwork. all applies to every supported surface. layout only stages a named native copy via /getheme layout; x,y are offsets from screen center.'];
    if(detail){
      const stateText=JSON.stringify(state);
      const summary=stateText.length<6200?stateText:JSON.stringify({revision:state.revision,label:state.label,locks:state.locks,dials:Object.keys(state.dials),positions:state.positions,windows:Object.keys(state.styles)});
      message.push('Windows '+scopes.join(', ')+'. Installed artwork: '+c.assets.join(', '),
        'Fields and defaults '+JSON.stringify(S.defaults)+'. Colors are #RRGGBB. opacity/glow 0..1, border 0..12, titleSize 9..32. titleFont native/serif/sans/display. layers replace the selected window layer list.',
        'native sets what happens to Blizzard\'s own window art: replace hides its backgrounds and borders so the theme surface shows, tint keeps their shapes recolored (backgrounds take surface, edges take trim), keep leaves them untouched and can cover the theme surface. The spellbook and talents share one outer window, styled by spellbook; their pages are separate panes. Dial positions are listed under positions.',
        'A layer needs shape (line/ring/diamond/rectangle/art), anchor (TOPLEFT/TOP/TOPRIGHT/LEFT/CENTER/RIGHT/BOTTOMLEFT/BOTTOM/BOTTOMRIGHT), width, height, color. Optional x,y offsets, opacity, thickness, angle, pulseSeconds, asset. Art requires an installed asset ID. Width and height 1..1024. Rectangles and art can pulse.',
        'Edit supports lock/unlock arrays of field names. Batch order: restore, edits, defineDials, turn, layout. Restore with {"revision":N,"scopes":["menu"]}. Dials: defineDials:[{id:"depth",bindings:[{scope:"menu",field:"opacity",low:0.2,high:1}]}], turn:{id:"depth",value:0.5}. Layout: {unit:"target",x:0,y:-100}, or null. Unit player/target/focus. Do not simulate stored art by claiming to generate it.',
        'Current theme '+summary,'Recent revisions '+JSON.stringify(c.history));
      if(c.inGame.pending.length)message.push('The player also edits the theme in-game with /getheme. These edits are not in a revision yet and override the published values in-game. Your next publish includes them first, as their own revision, then applies your change on top. Build on them unless asked otherwise: '+JSON.stringify(c.inGame.pending).slice(0,3000));
    }
    return '\n'+message.join('\n');
  }catch(e){return '\nTheme Studio unavailable: '+e.message;}
}
function consume(cfg,text){
  const blocks=[...text.matchAll(/^```wowtheme[ \t]*\r?\n([\s\S]*?)^```[ \t]*(?=\r?$)/gmi)];
  if(!blocks.length)return text;
  if(blocks.length!==1)return 'Theme unchanged. Expected one theme request.';
  try{
    if(blocks[0][1].length>65536)throw Error('Theme request too large');
    const result=apply(cfg,JSON.parse(blocks[0][1]));
    const prose=text.replace(blocks[0][0],'').trim();
    let note=result.published?'Theme revision '+result.revision+' published. Type /reload to apply.':'No theme values changed.';
    if(result.tweaks)note+=' Your '+result.tweaks.applied+' in-game edit'+(result.tweaks.applied===1?'':'s')+' became revision '+result.tweaks.revision+' first.'+
      (result.tweaks.skipped.length?' Skipped: '+result.tweaks.skipped.join('; ')+'.':'');
    if(result.unreadable)note+=' Your in-game edits could not be read ('+result.unreadable+') and stay in-game for now.';
    if(result.changed.length)note+=' Updated: '+result.changed.join(', ')+'.';
    if(result.locked.length)note+=' Preserved locks: '+result.locked.join(', ')+'.';
    return (prose+'\n\n'+note).trim();
  }catch(e){return 'Theme unchanged. '+e.message;}
}
// The addon's copy of the schema, so the in-game editor offers exactly what
// the publisher accepts. Regenerate with: node wow-ai/bridge/theme-studio.js --schema
const ADDON=path.resolve(__dirname,'../../integrations/theme-studio/GoblinEyeThemes');
function bundledArt(){
  const dir=path.join(ADDON,'Art');
  return fs.existsSync(dir)?fs.readdirSync(dir).filter(n=>/^[a-z][a-z0-9_]{0,31}\.tga$/.test(n)).map(n=>n.slice(0,-4)).sort():[];
}
function spec(f){
  if(f.type==='boolean')return {kind:'boolean'};
  if(f.type==='number')return {kind:'number',min:f.minimum,max:f.maximum};
  if(f.enum)return {kind:'choice',values:f.enum};
  if(f.type==='array')return {kind:'layers',max:f.maxItems};
  if(f.pattern&&f.pattern.includes('A-Fa-f0-9'))return {kind:'color'};
  return {kind:'asset'};
}
function luaSchema(art=bundledArt()){
  const assets={...S.assets};
  for(const id of art)assets[id]='Interface/AddOns/GoblinEyeThemes/Art/'+id;
  const schema={scopes,windows:S.surfaces,fields:Object.keys(S.fields),
    spec:Object.fromEntries(Object.entries(S.fields).map(([k,f])=>[k,spec(f)])),
    layerFields:Object.keys(S.layer.properties),
    layerSpec:Object.fromEntries(Object.entries(S.layer.properties).map(([k,f])=>[k,spec(f)])),
    defaults:S.defaults,layerDefaults:S.layerDefaults,assets};
  return '-- Generated from wow-ai/bridge/theme-schema.js by `node wow-ai/bridge/theme-studio.js --schema`. Do not edit.\n'+
    'local _, ns = ...\nns.schema = '+lua(schema)+'\n';
}
if(require.main===module&&process.argv[2]==='--schema'){
  fs.writeFileSync(path.join(ADDON,'Schema.lua'),luaSchema());
  console.log('Wrote '+path.join(ADDON,'Schema.lua'));
}
module.exports={installed,capabilities,apply,consume,guidance,importArt,luaSchema};
