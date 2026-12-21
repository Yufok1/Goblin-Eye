'use strict';
const fs=require('node:fs'), path=require('node:path'), crypto=require('node:crypto');
const Files=require('./fs-retry');
function installThemes(root,addonDir){
  const src=path.join(root,'integrations','theme-studio','GoblinEyeThemes');
  const dest=path.join(addonDir,'GoblinEyeThemes');
  if(!fs.statSync(addonDir).isDirectory())throw Error('WoW AddOns directory missing');
  if(fs.existsSync(dest)&&(fs.lstatSync(dest).isSymbolicLink()||
      !fs.existsSync(path.join(dest,'GoblinEyeThemes.toc'))))
    throw Error('Existing theme folder is not a recognized installation');
  fs.mkdirSync(dest,{recursive:true});
  const files=['Published.lua','Schema.lua','Theme.lua','Studio.lua',...fs.readdirSync(path.join(src,'Art')).map(n=>path.join('Art',n)),'GoblinEyeThemes.toc'];
  for(const name of files){
    const target=path.join(dest,name);
    if(fs.existsSync(target)&&fs.lstatSync(target).isSymbolicLink())throw Error('Refusing linked file '+name);
    if(name==='Published.lua'&&fs.existsSync(target))continue;
    const parent=path.dirname(target);
    fs.mkdirSync(parent,{recursive:true});
    if(fs.lstatSync(parent).isSymbolicLink())throw Error('Refusing linked asset directory');
    const temp=target+'.'+crypto.randomUUID()+'.tmp';
    try{fs.copyFileSync(path.join(src,name),temp,fs.constants.COPYFILE_EXCL);Files.renameSync(temp,target);}
    finally{fs.rmSync(temp,{force:true});}
  }
  return dest;
}
if(require.main===module){
  const cfg=JSON.parse(fs.readFileSync(path.join(__dirname,'config.json'),'utf8'));
  console.log('Installed Theme Studio in '+installThemes(path.resolve(__dirname,'../..'),cfg.addonDir));
}
module.exports={installThemes};

