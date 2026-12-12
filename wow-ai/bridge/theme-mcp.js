#!/usr/bin/env node
'use strict';
// Dedicated local stdio endpoint. It shares the publisher with in-game chat.
const fs=require('node:fs'), path=require('node:path'), readline=require('node:readline');
const S=require('./theme-schema'), studio=require('./theme-studio');
const tools=[
  {name:'import_theme_art',description:'Import player-supplied or generated uncompressed 32-bit TGA artwork and return its immutable asset ID.',inputSchema:{type:'object',required:['id','tgaBase64'],additionalProperties:false,properties:{id:{type:'string',pattern:'^[a-z][a-z0-9_]{0,19}$'},tgaBase64:{type:'string',minLength:28,maxLength:5592440,pattern:'^[A-Za-z0-9+/]+={0,2}$'}}}},
  {name:'describe_theme',description:'Inspect theme revision, locks, visual vocabulary, artwork, named dials and the player in-game edits not yet in a revision. Optionally inspect one window.',inputSchema:{type:'object',properties:{scope:{type:'string',enum:Object.keys(S.surfaces)}},additionalProperties:false}},
  {name:'publish_theme',description:'Publish a revision for the next player /reload. Set enabled:true to style a window. Restore from a listed revision to undo. Layout coordinates are UI units relative to screen center and stage a named native Edit Mode copy.',inputSchema:S.change}
];
function dispatch(req,cfg){
  if(req.jsonrpc!=='2.0')throw Object.assign(Error('Invalid request'),{code:-32600});
  if(req.method==='initialize'){
    const versions=['2025-11-25','2025-06-18','2025-03-26','2024-11-05'];
    return {protocolVersion:versions.includes(req.params?.protocolVersion)?req.params.protocolVersion:versions[0],
      capabilities:{tools:{}},serverInfo:{name:'goblin-eye-themes',version:'0.1.0'}};
  }
  if(req.method==='ping')return {};
  if(req.method==='tools/list')return {tools};
  if(req.method!=='tools/call')throw Object.assign(Error('Unknown method'),{code:-32601});
  const tool=tools.find(t=>t.name===req.params?.name);
  if(!tool)throw Object.assign(Error('Unknown tool'),{code:-32602});
  try{
    const args=req.params.arguments||{};
    S.validate(args,tool.inputSchema);
    let value;
    if(tool.name==='import_theme_art')value=studio.importArt(cfg,args.id,Buffer.from(args.tgaBase64,'base64'));
    else if(tool.name==='publish_theme')value=studio.apply(cfg,args);
    else {
      const c=studio.capabilities(cfg);
      if(args.scope)value={scope:args.scope,revision:c.current.revision,style:{...c.defaults,...c.current.styles[args.scope]},
        locks:c.current.locks[args.scope]||[],dials:c.current.dials,positions:c.current.positions||{},assets:c.assets,history:c.history,
        inGame:{...c.inGame,pending:c.inGame.pending.filter(e=>e.scope===args.scope||e.kind==='turn')}};
      else value=c;
    }
    return {content:[{type:'text',text:JSON.stringify(value)}]};
  }catch(e){return {isError:true,content:[{type:'text',text:e.message}]};}
}
if(require.main===module){
  const config=JSON.parse(fs.readFileSync(path.join(__dirname,'config.json'),'utf8'));
  const lines=readline.createInterface({input:process.stdin});
  lines.on('line',line=>{
    let req,reply;
    try{
      req=JSON.parse(line);
      if(req.id===undefined)return;
      reply={jsonrpc:'2.0',id:req.id,result:dispatch(req,config)};
    }catch(e){reply={jsonrpc:'2.0',id:req?.id??null,error:{code:e.code||-32700,message:e.message}};}
    process.stdout.write(JSON.stringify(reply)+'\n');
  });
}
module.exports={dispatch};

