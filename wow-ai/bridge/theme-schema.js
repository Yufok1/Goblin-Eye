'use strict';

// The same contract drives validation, agent discovery and in-game rendering.
// A dotted name is a pane inside a window: Forever draws the spellbook pages
// and the talent tree on child panels that cover their window's own surface.
const surfaces = {
  menu: ['GameMenuFrame'],
  spellbook: ['PlayerSpellsFrame', 'PlayerSpellsFrame.SpellBookFrame', 'SpellBookFrame'],
  bags: ['ContainerFrameCombinedBags', ...Array.from({length: 13}, (_, i) => 'ContainerFrame' + (i + 1))],
  character: ['CharacterFrame'],
  talents: ['PlayerSpellsFrame.TalentsFrame', 'PlayerSpellsFrame.SpecFrame', 'PlayerTalentFrame', 'ClassTalentFrame'],
  quests: ['QuestLogFrame', 'QuestFrame'], map: ['WorldMapFrame'], bank: ['BankFrame'],
  auction: ['AuctionHouseFrame', 'AuctionFrame'], vendor: ['MerchantFrame'],
  mail: ['MailFrame'], trade: ['TradeFrame'], professions: ['TradeSkillFrame', 'ProfessionsFrame'],
  settings: ['SettingsPanel'], friends: ['FriendsFrame'], guild: ['GuildFrame', 'CommunitiesFrame'],
  loot: ['LootFrame'], trainer: ['ClassTrainerFrame'], chat: ['WoWAIFrame'],
};
const anchors = ['TOPLEFT','TOP','TOPRIGHT','LEFT','CENTER','RIGHT','BOTTOMLEFT','BOTTOM','BOTTOMRIGHT'];
const color = {type:'string', pattern:'^#[A-Fa-f0-9]{6}$'};
const range = (min,max) => ({type:'number',minimum:min,maximum:max});
const choice = values => ({type:'string',enum:values});
const object = (properties, required=[]) => ({type:'object',properties,required,additionalProperties:false});
const array = (items,maxItems) => ({type:'array',items,maxItems});
const word = {type:'string',pattern:'^[a-z][a-z0-9_]{0,31}$'};
const name = {type:'string',minLength:1,maxLength:48,pattern:'^[^\\x00-\\x1f|]+$'};
const assets = {
  solid:'Interface/Buttons/WHITE8X8', parchment:'Interface/QuestFrame/QuestBG',
  stone:'Interface/DialogFrame/UI-DialogBox-Background', leather:'Interface/FrameGeneral/UI-Background-Rock',
};
const layer = object({
  shape:choice(['rectangle','line','ring','diamond','art']), anchor:choice(anchors),
  x:range(-1024,1024), y:range(-1024,1024), width:range(1,1024), height:range(1,1024),
  thickness:range(1,12), color, opacity:range(0,1), angle:range(-180,180),
  pulseSeconds:range(0,20), asset:word,
},['shape','anchor','width','height','color']);
const fields = {
  enabled:{type:'boolean'}, surface:color, ink:color, trim:color, accent:color,
  opacity:range(0,1), border:range(0,12), glow:range(0,1), titleSize:range(9,32),
  titleFont:choice(['native','serif','sans','display']), material:word,
  // Blizzard's own backgrounds and edges: hidden, recolored, or left as they are.
  native:choice(['replace','tint','keep']),
  layers:array(layer,24)
};
const defaults={enabled:false,surface:'#16121F',ink:'#F2EADA',trim:'#887096',accent:'#AF83DC',
  opacity:0.84,border:2,glow:0.3,titleSize:16,titleFont:'native',material:'solid',native:'replace',layers:[]};
// What a new layer starts as, and the values an omitted optional layer field means.
const layerDefaults={shape:'rectangle',anchor:'CENTER',x:0,y:0,width:64,height:64,thickness:2,color:'#AF83DC',
  opacity:1,angle:0,pulseSeconds:0};
const scope=choice(['all',...Object.keys(surfaces)]);
const binding=object({scope,field:choice(Object.keys(fields).filter(k=>fields[k].type==='number')),
  low:{type:'number'},high:{type:'number'}},['scope','field','low','high']);
const layout = object({unit:choice(['player','target','focus']),x:range(-2000,2000),y:range(-1200,1200)},
  ['unit','x','y']);
const edits=object({scope, set:object(fields), lock:array(choice(Object.keys(fields)),20),
  unlock:array(choice(Object.keys(fields)),20)},['scope']);
const change=object({
  baseRevision:{type:'integer',minimum:0},label:name, edits:array(edits,40),
  defineDials:array(object({id:word,bindings:array(binding,24)},['id','bindings']),12),
  turn:object({id:word,value:range(0,1)},['id','value']),
  restore:object({revision:{type:'integer',minimum:0},scopes:array(scope,24)},['revision','scopes']),
  layout:{anyOf:[layout,{type:'null'}]},
},['baseRevision','label']);

function validate(value,s,path='request') {
  const fail=msg=>{throw Error(path+' '+msg);};
  if(s.anyOf){for(const sub of s.anyOf){try{validate(value,sub,path);return;}catch{}}
    fail('does not match a supported value');}
  if(s.type==='array'){
    if(!Array.isArray(value)||value.length>s.maxItems)fail('must be an array of at most '+s.maxItems);
    value.forEach((v,i)=>validate(v,s.items,path+'['+i+']'));return;
  }
  if(s.type==='object'){
    if(!value||typeof value!=='object'||Array.isArray(value))fail('must be an object');
    for(const k of s.required||[])if(!Object.hasOwn(value,k))fail('requires '+k);
    for(const [k,v] of Object.entries(value)){
      if(!Object.hasOwn(s.properties,k))fail('has unknown field '+k);
      validate(v,s.properties[k],path+'.'+k);
    }
    return;
  }
  if(s.type==='null'){if(value!==null)fail('must be null');return;}
  if(s.type==='number'||s.type==='integer'){
    if(!Number.isFinite(value)||(s.type==='integer'&&!Number.isSafeInteger(value))||
      value<s.minimum||value>s.maximum)fail('outside its numeric range');return;
  }
  if(typeof value!==s.type)fail('must be '+s.type);
  if(s.enum&&!s.enum.includes(value))fail('must be one of '+s.enum.join(', '));
  if(s.pattern&&!new RegExp(s.pattern).test(value))fail('has an invalid format');
  if(value.length<s.minLength||value.length>s.maxLength)fail('has invalid length');
}
module.exports={surfaces,assets,defaults,layerDefaults,layer,change,fields,validate};
