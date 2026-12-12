'use strict';
// The player's own Theme Studio edits, as WoW last saved them (on /reload or
// logout). WoW writes them into the addon's SavedVariables; this reads that
// file as data. It never runs the file: a small reader covers the table
// syntax WoW writes, and anything else is refused.
const fs=require('node:fs'), path=require('node:path');
const S=require('./theme-schema');
const MAX_BYTES=4*1024*1024, MAX_DEPTH=32;
const ESCAPES={n:'\n',t:'\t',r:'\r',a:'\x07',b:'\b',f:'\f',v:'\v','\\':'\\','"':'"',"'":"'",'\n':'\n'};

function parseSaved(src,name){
  const start=new RegExp('^'+name+'\\s*=','m').exec(src);
  if(!start)return null;
  let i=start.index+start[0].length;
  const fail=msg=>{throw Error('SavedVariables '+msg+' at offset '+i);};
  function space(){
    for(;;){
      while(i<src.length&&/\s/.test(src[i]))i++;
      if(!src.startsWith('--',i))return;
      const block=src.startsWith('--[[',i), end=block?src.indexOf(']]',i):src.indexOf('\n',i);
      i=end<0?src.length:end+(block?2:1);
    }
  }
  function string(){
    const quote=src[i++];let out='';
    while(i<src.length&&src[i]!==quote){
      const c=src[i++];
      if(c==='\n')fail('unfinished string');
      if(c!=='\\'){out+=c;continue;}
      const e=src[i++];
      if(/[0-9]/.test(e)){let digits=e;while(digits.length<3&&/[0-9]/.test(src[i]))digits+=src[i++];out+=String.fromCharCode(Number(digits));}
      else if(Object.hasOwn(ESCAPES,e))out+=ESCAPES[e];
      else fail('unknown escape');
    }
    if(src[i++]!==quote)fail('unfinished string');
    return out;
  }
  function value(depth){
    if(depth>MAX_DEPTH)fail('nesting too deep');
    space();
    if(src[i]==='{')return table(depth);
    if(src[i]==='"'||src[i]==="'")return string();
    const m=/^(?:true|false|nil|-?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?)/.exec(src.slice(i,i+64));
    if(!m)fail('unexpected value');
    i+=m[0].length;
    return m[0]==='true'?true:m[0]==='false'?false:m[0]==='nil'?null:Number(m[0]);
  }
  function table(depth){
    i++;
    const entries=[];let next=1;
    for(;;){
      space();
      if(src[i]==='}'){i++;break;}
      if(i>=src.length)fail('unfinished table');
      let key;
      if(src[i]==='['){
        i++;key=value(depth+1);space();
        if(src[i++]!==']')fail('expected ]');
        space();if(src[i++]!=='=')fail('expected =');
      }else{
        const m=/^([A-Za-z_][A-Za-z0-9_]*)\s*=(?!=)/.exec(src.slice(i,i+128));
        if(m){key=m[1];i+=m[0].length;}else key=next++;
      }
      entries.push([key,value(depth+1)]);
      space();
      if(src[i]===','||src[i]===';')i++;
      else if(src[i]!=='}')fail('expected , or }');
    }
    // Keys 1..n in order make a list, the way WoW writes one.
    if(entries.length&&entries.every(([k],n)=>k===n+1))return entries.map(([,v])=>v);
    const out={};
    for(const [k,v] of entries)if(k!=='__proto__'&&(typeof k==='string'||typeof k==='number'))out[k]=v;
    return out;
  }
  return value(0);
}

function savedFile(cfg){
  return cfg.savedVariablesFile?path.join(path.dirname(cfg.savedVariablesFile),'GoblinEyeThemes.lua'):null;
}
const stamped=e=>e&&typeof e==='object'&&Number.isSafeInteger(e.seq)&&e.seq>0;
// An empty Lua table comes back as {}; a layer list wants [].
const tidy=(field,value)=>field==='layers'&&value&&typeof value==='object'&&!Array.isArray(value)&&!Object.keys(value).length?[]:value;
function entries(db){
  const out=[];
  if(!db||typeof db!=='object'||Array.isArray(db))return out;
  for(const [group,kind] of [['tweaks','field'],['locks','lock']]){
    const scopes=db[group];
    if(!scopes||typeof scopes!=='object')continue;
    for(const [scope,fields] of Object.entries(scopes)){
      if(!Object.hasOwn(S.surfaces,scope)||!fields||typeof fields!=='object')continue;
      for(const [field,e] of Object.entries(fields))
        if(Object.hasOwn(S.fields,field)&&stamped(e))out.push({kind,scope,field,value:tidy(field,e.value),seq:e.seq});
    }
  }
  if(db.turns&&typeof db.turns==='object')for(const [dial,e] of Object.entries(db.turns))
    if(/^[a-z][a-z0-9_]{0,31}$/.test(dial)&&stamped(e))out.push({kind:'turn',dial,value:e.value,seq:e.seq});
  return out.sort((a,b)=>a.seq-b.seq);
}
// Every saved edit with its sequence number. A missing file means no edits;
// an unreadable one is reported and its edits are left for a later publish.
function readTweaks(cfg){
  const file=savedFile(cfg);
  if(!file||!fs.existsSync(file))return {entries:[],error:null};
  try{
    if(fs.statSync(file).size>MAX_BYTES)throw Error('SavedVariables file is too large');
    return {entries:entries(parseSaved(fs.readFileSync(file,'utf8'),'GoblinEyeThemesDB')),error:null};
  }catch(e){return {entries:[],error:e.message};}
}
module.exports={parseSaved,readTweaks,savedFile,entries};
