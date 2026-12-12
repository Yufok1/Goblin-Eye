'use strict';
const test=require('node:test'),assert=require('node:assert/strict'),fs=require('node:fs'),
  os=require('node:os'),path=require('node:path');
const {lua,lauxlib,lualib,to_luastring,to_jsstring}=require('fengari');
const studio=require('../bridge/theme-studio'),{dispatch}=require('../bridge/theme-mcp');
const {installThemes}=require('../bridge/theme-install');
const {parseSaved}=require('../bridge/theme-saved');
const root=path.resolve(__dirname,'../..');
const ADDON_FILES=['Published.lua','Schema.lua','Theme.lua','Studio.lua'];
function fixture(t){
  const base=fs.mkdtempSync(path.join(os.tmpdir(),'ge-theme-test-'));
  t.after(()=>fs.rmSync(base,{recursive:true,force:true}));
  const addonDir=path.join(base,'AddOns'),saved=path.join(base,'SavedVariables');
  fs.mkdirSync(addonDir);fs.mkdirSync(saved);
  return {addonDir,savedVariablesFile:path.join(saved,'WoWAI.lua'),themeSaves:path.join(saved,'GoblinEyeThemes.lua'),
    dir:installThemes(root,addonDir)};
}
const change=(n,edits)=>({baseRevision:n,label:'Change '+n,edits});
// Run the installed addon in Lua the way WoW does: each file gets the addon
// name and a shared namespace, then the SavedVariables chunk, then the check.
// Returns the named globals as strings.
function runAddon(cfg,setup,check,{saved,want=[]}={}){
  const L=lauxlib.luaL_newstate();
  lualib.luaL_openlibs(L);
  const run=(src,name,addon)=>{
    const code=to_luastring(src);
    if(lauxlib.luaL_loadbuffer(L,code,code.length,to_luastring('@'+name))!==lua.LUA_OK)
      throw Error(to_jsstring(lua.lua_tostring(L,-1)));
    if(addon){lua.lua_pushstring(L,to_luastring('GoblinEyeThemes'));lua.lua_getglobal(L,to_luastring('NS'));}
    if(lua.lua_pcall(L,addon?2:0,0,0)!==lua.LUA_OK)throw Error(to_jsstring(lua.lua_tostring(L,-1)));
  };
  try{
    run(fs.readFileSync(path.join(__dirname,'theme_wow_fake.lua'),'utf8')+'\nNS={}\n'+setup,'setup');
    for(const f of ADDON_FILES)run(fs.readFileSync(path.join(cfg.dir,f),'utf8'),f,true);
    if(saved)run(saved,'SavedVariables');
    run(check,'check');
    const out={};
    for(const name of want){
      lua.lua_getglobal(L,to_luastring(name));
      out[name]=lua.lua_isstring(L,-1)?to_jsstring(lua.lua_tostring(L,-1)):null;
      lua.lua_pop(L,1);
    }
    return out;
  }finally{lua.lua_close(L);}
}
// Frames shaped like Forever's: the Esc menu's backdrop lives on its Border
// child, and the spellbook pages are a child pane covering their window.
const foreverFrames=`
  border=NewFrame(); menuBg=Region(border,"Texture","BACKGROUND"); menuEdge=Region(border,"Texture","BORDER")
  header=NewFrame(); headerArt=Region(header,"Texture","BACKGROUND"); header.Text=Region(header,"FontString","OVERLAY")
  GameMenuFrame=NewFrame({Border=border,Header=header})
  nine=NewFrame(); piece=Region(nine,"Texture","BORDER")
  title=Region(NewFrame(),"FontString","OVERLAY")
  pages=NewFrame(); bookArt=Region(pages,"Texture","BACKGROUND")
  talents=NewFrame(); treeArt=Region(talents,"Texture","BACKGROUND")
  PlayerSpellsFrame=NewFrame({NineSlice=nine,TitleContainer={TitleText=title},SpellBookFrame=pages,TalentsFrame=talents})
  windowBg=Region(PlayerSpellsFrame,"Texture","BACKGROUND"); windowIcon=Region(PlayerSpellsFrame,"Texture","OVERLAY")
  bagBg=NewFrame(); bagArt=Region(bagBg,"Texture","BACKGROUND")
  ContainerFrame1=NewFrame({Bg=bagBg})
  Settings={RegisterCanvasLayoutCategory=function(panel,name) CATEGORY={panel=panel,name=name}; return CATEGORY end,
    RegisterAddOnCategory=function(c) REGISTERED=c end}
`;

test('chat publishes first revision, same publisher serves MCP, locks and scoped restore survive reinstall',t=>{
  const cfg=fixture(t);
  const first=change(0,[{scope:'all',set:{enabled:true,glow:.6}},{scope:'bags',lock:['glow']}]);
  assert.match(studio.consume(cfg,'Applied\n```wowtheme\n'+JSON.stringify(first)+'\n```'),/Theme revision 1 published/);
  const response=dispatch({jsonrpc:'2.0',method:'tools/call',params:{name:'publish_theme',arguments:{
    baseRevision:1,label:'Adjust depth',defineDials:[{id:'depth',bindings:[{scope:'all',field:'glow',low:0,high:1}]}],turn:{id:'depth',value:.2},
    edits:[{scope:'spellbook',set:{material:'vellum'}}]}}},cfg);
  assert.equal(JSON.parse(response.content[0].text).revision,2);
  assert.ok(!response.isError);
  installThemes(root,cfg.addonDir);
  const c=studio.capabilities(cfg);
  assert.equal(c.current.styles.menu.glow,.2);
  assert.equal(c.current.styles.bags.glow,.6);
  assert.deepEqual(c.current.locks.bags,['glow']);
  assert.throws(()=>studio.apply(cfg,first),/Stale/);
  studio.apply(cfg,{baseRevision:2,label:'Bring the menu back',restore:{revision:1,scopes:['menu']}});
  assert.equal(studio.capabilities(cfg).current.styles.menu.glow,.6);
  assert.equal(studio.capabilities(cfg).current.styles.spellbook.material,'vellum');
});
test('invalid fields, assets, malformed commands and out-of-range values leave the file intact',t=>{
  const cfg=fixture(t),file=path.join(cfg.dir,'Published.lua'),old=fs.readFileSync(file);
  for(const set of [{material:'missing'},{glow:3},{run:'arbitrary'},{layers:[{shape:'art',anchor:'TOP',width:30,height:30,color:'#111111',asset:'missing'}]}])
    assert.throws(()=>studio.apply(cfg,change(0,[{scope:'menu',set:{enabled:true}},{scope:'bags',set}])));
  assert.match(studio.consume(cfg,'```wowtheme\ninvalid\n```'),/unchanged/);
  assert.deepEqual(fs.readFileSync(file),old);
  assert.ok(studio.capabilities(cfg).assets.includes('cut_crystal'));
});
test('the addon schema is generated from the publisher schema',()=>{
  const file=path.join(root,'integrations/theme-studio/GoblinEyeThemes/Schema.lua');
  assert.equal(fs.readFileSync(file,'utf8'),studio.luaSchema(),'Run node wow-ai/bridge/theme-studio.js --schema');
});
test('styles each frame once, waits out combat, and drafts a native layout on a copy',t=>{
  const cfg=fixture(t);
  studio.apply(cfg,{baseRevision:0,label:'Cosmic',
    edits:[{scope:'all',set:{enabled:true,layers:[{shape:'ring',anchor:'TOP',width:26,height:26,color:'#993366'},
      {shape:'art',anchor:'TOP',width:32,height:32,color:'#ffffff',asset:'cut_crystal',pulseSeconds:3}]}}],
    layout:{unit:'target',x:24,y:60}});
  runAddon(cfg,'GameMenuFrame=NewFrame()',`
  Fire("ADDON_LOADED","GoblinEyeThemes")
  local first=GameMenuFrame.made; assert(first>0 and GameMenuFrame.lines==32, "menu styled with its ornaments")
  COMBAT=true; SpellBookFrame=NewFrame(); Fire("BAG_OPEN"); assert(SpellBookFrame.made==0, "nothing styled in combat")
  COMBAT=false; Fire("PLAYER_REGEN_ENABLED")
  assert(SpellBookFrame.made>0 and GameMenuFrame.made==first and GameMenuFrame.lines==32, "late window styled once")
  Enum={EditModeSystem={UnitFrame=2},EditModeUnitFrameSystemIndices={Target=3}}
  source={systems={{system=2,systemIndex=3,anchorInfo={offsetX=2}},{system=8,systemIndex=1}}}
  EditModeManagerFrame={IsShown=function() return true end,HasActiveChanges=function() return false end,
    GetActiveLayoutInfo=function() return source end,ShowNewLayoutDialog=function(_,copy) draft=copy end}
  assert(not draft); SlashCmdList.GOBLINEYETHEMES("layout")
  assert(draft.systems[1].anchorInfo.offsetX==24 and draft.systems[1].anchorInfo.offsetY==60)
  assert(source.systems[1].anchorInfo.offsetX==2 and draft.systems[2].system==8)
  `);
});
test('Forever windows: theme shows over native backdrops, panes carry ornaments, titles keep valid font flags',t=>{
  const cfg=fixture(t);
  studio.apply(cfg,{baseRevision:0,label:'Grimoire',edits:[
    {scope:'menu',set:{enabled:true,native:'tint',surface:'#204060',trim:'#C08040',ink:'#FF0000',titleFont:'serif'}},
    {scope:'spellbook',set:{enabled:true,layers:[{shape:'ring',anchor:'CENTER',width:40,height:40,color:'#993366'}]}},
    {scope:'bags',set:{enabled:true,native:'keep'}}]});
  runAddon(cfg,foreverFrames,`
  Fire("ADDON_LOADED","GoblinEyeThemes")
  -- tint: backdrop takes the surface color, edges the trim, nothing hidden.
  assert(menuBg.desat and Near(menuBg.vc[1],0x20/255) and Near(menuBg.vc[3],0x60/255) and menuBg.alpha==1, "menu backdrop tinted")
  assert(menuEdge.desat and Near(menuEdge.vc[1],0xC0/255), "menu edge takes trim")
  assert(headerArt.desat, "header plate tinted")
  assert(header.Text.font[1]=="Fonts\\\\SERIF.TTF" and header.Text.font[3]=="", "header title font with string flags")
  assert(Near(header.Text.ink[1],1) and header.Text.ink[2]==0, "header title ink")
  -- replace: window art, edges and the pages' book art are hidden.
  assert(windowBg.alpha==0 and piece.alpha==0 and bookArt.alpha==0, "spellbook native art hidden")
  assert(windowIcon.alpha==1, "overlay art such as the portrait stays")
  assert(title.font and title.font[3]=="", "window title styled")
  for _,r in ipairs(PlayerSpellsFrame.regions) do
    if r~=windowBg and r~=windowIcon then assert(r.alpha==1, "theme texture stayed visible") end
  end
  assert(pages.made==1 and pages.lines==32, "pane gets a surface and the ring")
  assert(PlayerSpellsFrame.lines==0 and PlayerSpellsFrame.made>1, "window gets edges but not the ornaments")
  assert(talents.made==0 and treeArt.alpha==1, "talents pane untouched while talents are off")
  assert(bagArt.alpha==1 and not bagArt.desat and ContainerFrame1.made>0, "bags keep native art")
  local before=pages.made; Fire("PLAYER_LOGIN"); assert(pages.made==before, "styled once")
  `);
});
test('the in-game editor changes every setting live, with locks, dials, layers, history and resets',t=>{
  const cfg=fixture(t);
  studio.apply(cfg,{baseRevision:0,label:'First',defineDials:[{id:'ritual',bindings:[{scope:'menu',field:'glow',low:0,high:1}]}],
    edits:[{scope:'menu',set:{enabled:true}},{scope:'spellbook',set:{enabled:true,surface:'#204060',
      layers:[{shape:'ring',anchor:'CENTER',width:40,height:40,color:'#993366'}]}}]});
  studio.apply(cfg,change(1,[{scope:'spellbook',set:{surface:'#300000'}}]));
  runAddon(cfg,foreverFrames,`
  Fire("ADDON_LOADED","GoblinEyeThemes")
  assert(REGISTERED and REGISTERED.name=="Goblin Eye Theme Studio", "listed under Options, AddOns")
  SlashCmdList.GOBLINEYETHEMES("")
  local ui, db = NS.ui, GoblinEyeThemesDB
  assert(GoblinEyeThemeStudio:IsShown(), "/getheme opens the editor")
  Click(ui.scope)
  assert(ui.scope.text=="Spellbook" and ui.fields.enabled.check:GetChecked()==true, "window picker")
  assert(ui.fields.surface.edit:GetText()=="#300000", "shows the published value")
  assert(NS.Pending()==0, "showing values writes nothing")
  -- Sliders, hex colors and choices restyle the open window at once.
  Drag(ui.fields.glow.slider, 0.8)
  assert(Near(db.tweaks.spellbook.glow.value,0.8) and ui.fields.glow.edit:GetText()=="0.8")
  local glowing=false
  for _,r in ipairs(PlayerSpellsFrame.regions) do if r.layer=="OVERLAY" and r.ct and r.shown and Near(r.ct[4],0.48) then glowing=true end end
  assert(glowing, "glow outline follows the slider")
  Type(ui.fields.trim.edit, "ff0000")
  assert(db.tweaks.spellbook.trim.value=="#FF0000", "hex color typed without #")
  Type(ui.fields.border.edit, "40")
  assert(db.tweaks.spellbook.border.value==12, "typed numbers are kept in range")
  Click(ui.fields.native.choice)
  assert(windowBg.alpha==1 and windowBg.desat and bookArt.desat, "recolor Blizzard's art")
  Click(ui.fields.native.choice)
  assert(not windowBg.desat and windowBg.vc[1]==1 and windowBg.alpha==1, "keep restores it")
  Click(ui.fields.native.choice, "RightButton"); Click(ui.fields.native.choice); Click(ui.fields.native.choice)
  assert(windowBg.alpha==0 and ui.fields.native.choice.text=="Hide it", "choices step both ways and wrap")
  -- Turning a window off gives Blizzard's look back.
  Click(ui.fields.enabled.check)
  assert(windowBg.alpha==1 and title.font[1]=="Fonts\\\\OLD.TTF" and Near(title.ink[2],0.82) and pages.lines==32, "off restores the original")
  Click(ui.fields.enabled.check)
  -- Layers: add, remove and edit, reusing their lines.
  Click(ui.addLayer)
  assert(#NS.Style("spellbook").layers==2 and pages.lines==64, "layer added")
  Click(ui.removeLayer)
  local made=pages.lines
  for _,w in ipairs({40,60,80}) do Drag(ui.layer.width.slider, w) end
  assert(pages.lines==made and NS.Style("spellbook").layers[1].width==80, "layer edits reuse their lines")
  for _=1,2 do Click(ui.layer.shape.choice) end
  local art=NS.Style("spellbook").layers[1]
  assert(art.shape=="art" and art.asset=="cut_crystal", "an artwork layer starts with bundled art")
  -- AI locks, dials and history.
  Click(ui.locks.glow)
  assert(db.locks.spellbook.glow.value==true and NS.Locked("spellbook","glow"), "AI lock")
  Drag(ui.dials.ritual.slider, 0.6)
  assert(Near(db.turns.ritual.value,0.6) and Near(db.tweaks.menu.glow.value,0.6), "dial moves what it drives")
  Click(ui.restore)
  assert(NS.Style("spellbook").surface=="#204060", "restore this window from the previous revision")
  assert(NS.Pending()>0 and ui.resetWindow)
  Click(ui.resetWindow)
  assert(db.tweaks.spellbook==nil and db.locks.spellbook==nil and NS.Style("spellbook").surface=="#300000", "reset window")
  Click(ui.resetAll)
  assert(NS.Pending()==0 and Near(NS.Style("menu").glow,0.3), "reset all")
  SlashCmdList.GOBLINEYETHEMES("status")
  assert(PRINTED[#PRINTED]:find("revision 2", 1, true), "status line")
  `);
});
test('in-game edits round-trip: the next AI publish folds them in first, and newer edits stay on top',t=>{
  const cfg=fixture(t);
  studio.apply(cfg,{baseRevision:0,label:'Start',defineDials:[{id:'ritual',bindings:[{scope:'menu',field:'glow',low:0,high:1}]}],
    edits:[{scope:'menu',set:{enabled:true}}]});
  const first=runAddon(cfg,'',`
  Fire("ADDON_LOADED","GoblinEyeThemes")
  NS.Set("spellbook","enabled",true); NS.Set("spellbook","glow",0.9); NS.SetLock("spellbook","glow",true)
  NS.Turn("ritual",0.25)
  NS.Set("bags","layers",{{shape="ring",anchor="TOP",width=30,height=30,color="#112233"}})
  SAVED=Serialize("GoblinEyeThemesDB",GoblinEyeThemesDB)
  NS.Set("spellbook","surface","#00FF00")
  LATER=Serialize("GoblinEyeThemesDB",GoblinEyeThemesDB)
  `,{want:['SAVED','LATER']});
  // What WoW wrote at the last /reload: the AI sees those edits, not the newer one.
  fs.writeFileSync(cfg.themeSaves,first.SAVED);
  const seen=studio.capabilities(cfg).inGame.pending;
  assert.equal(seen.length,6);
  assert.ok(seen.some(e=>e.kind==='lock'&&e.scope==='spellbook'&&e.field==='glow'&&e.value===true));
  const result=studio.apply(cfg,{baseRevision:1,label:'Ember trim',edits:[{scope:'menu',set:{trim:'#FF6600'}},{scope:'spellbook',set:{glow:0.1}}]});
  assert.equal(result.tweaks.applied,6);
  assert.equal(result.tweaks.revision,2);
  assert.equal(result.revision,3);
  assert.deepEqual(result.locked,['spellbook.glow']);
  const c=studio.capabilities(cfg);
  assert.equal(c.history.at(-2).label,'Your in-game edits');
  assert.equal(c.inGame.pending.length,0,'folded edits are not offered again');
  assert.equal(c.current.positions.ritual,.25);
  // The next /reload: WoW saves the newer edit, the addon loads the new revision.
  runAddon(cfg,'',`
  Fire("ADDON_LOADED","GoblinEyeThemes")
  assert(NS.Pending()==1, "edits the AI folded in are dropped, the newer one stays")
  local book=NS.Style("spellbook")
  assert(book.enabled and book.surface=="#00FF00" and Near(book.glow,0.9), "the player's glow survives the AI under the lock")
  assert(NS.Locked("spellbook","glow"), "the lock is now published")
  assert(NS.Style("menu").trim=="#FF6600" and Near(NS.Style("menu").glow,0.25), "AI change and dial turn")
  assert(NS.DialPosition("ritual")==0.25 and #NS.Style("bags").layers==1)
  `,{saved:first.LATER});
  // An unreadable save is reported, and the AI still publishes.
  fs.writeFileSync(cfg.themeSaves,'GoblinEyeThemesDB = { ["seq"] = os.execute("calc") }');
  const blocked=studio.consume(cfg,'```wowtheme\n'+JSON.stringify(change(3,[{scope:'bags',set:{glow:.5}}]))+'\n```');
  assert.match(blocked,/revision 4 published/);
  assert.match(blocked,/could not be read/);
});
test('the SavedVariables reader takes what WoW writes and refuses code',()=>{
  const db=parseSaved([
    '',
    'GoblinEyeThemesDB = {',
    '["seq"] = 12,',
    '["tweaks"] = {',
    '["bags"] = {',
    '["layers"] = {',
    '["value"] = {',
    '{',
    '["shape"] = "ring",',
    '["width"] = 30.5,',
    '}, -- [1]',
    '},',
    '["seq"] = 4,',
    '},',
    '["ink"] = { ["value"] = "say \\"hi\\"\\n\\065", ["seq"] = 5 },',
    '},',
    '["__proto__"] = { ["polluted"] = true },',
    '},',
    '["empty"] = {',
    '},',
    '["note"] = \'single\'; -- comment',
    '}',
  ].join('\n'),'GoblinEyeThemesDB');
  assert.equal(db.seq,12);
  assert.deepEqual(db.tweaks.bags.layers.value,[{shape:'ring',width:30.5}]);
  assert.equal(db.tweaks.bags.ink.value,'say "hi"\nA');
  assert.deepEqual(db.empty,{});
  assert.equal(db.note,'single');
  assert.equal({}.polluted,undefined);
  assert.throws(()=>parseSaved('GoblinEyeThemesDB = { ["seq"] = os.execute("x") }','GoblinEyeThemesDB'),/unexpected value/);
  assert.throws(()=>parseSaved('GoblinEyeThemesDB = { "open"','GoblinEyeThemesDB'));
  assert.equal(parseSaved('OtherDB = {}','GoblinEyeThemesDB'),null);
});
test('dial positions persist for relative turns and restore with the whole theme; native values are validated',t=>{
  const cfg=fixture(t);
  studio.apply(cfg,{baseRevision:0,label:'Ritual',defineDials:[{id:'ritual',bindings:[{scope:'menu',field:'glow',low:0,high:1}]}],
    turn:{id:'ritual',value:.8},edits:[{scope:'menu',set:{enabled:true}}]});
  assert.equal(studio.capabilities(cfg).current.positions.ritual,.8);
  studio.apply(cfg,{baseRevision:1,label:'Halfway back',turn:{id:'ritual',value:.4}});
  const now=studio.capabilities(cfg).current;
  assert.equal(now.positions.ritual,.4);
  assert.equal(now.styles.menu.glow,.4);
  studio.apply(cfg,{baseRevision:2,label:'Undo',restore:{revision:1,scopes:['all']}});
  assert.equal(studio.capabilities(cfg).current.positions.ritual,.8);
  assert.throws(()=>studio.apply(cfg,change(3,[{scope:'menu',set:{native:'wild'}}])),/must be one of/);
  const described=JSON.parse(dispatch({jsonrpc:'2.0',method:'tools/call',params:{name:'describe_theme',arguments:{scope:'menu'}}},cfg).content[0].text);
  assert.equal(described.positions.ritual,.8);
  assert.equal(described.style.native,'replace');
});

