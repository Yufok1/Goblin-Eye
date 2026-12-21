'use strict';
const test=require('node:test'),assert=require('node:assert/strict');
const fs=require('fs'),os=require('os'),path=require('path');
const Files=require('../bridge/fs-retry');

test('rename retries a briefly locked target, then succeeds',()=>{
 const dir=fs.mkdtempSync(path.join(os.tmpdir(),'fs-retry-'));
 const real=fs.renameSync;let calls=0;
 try{
  fs.writeFileSync(path.join(dir,'a.tmp'),'new');
  fs.renameSync=(from,to)=>{if(++calls<3){const e=new Error('locked');e.code='EPERM';throw e;}return real(from,to);};
  Files.renameSync(path.join(dir,'a.tmp'),path.join(dir,'a.json'));
  assert.equal(calls,3);
  assert.equal(fs.readFileSync(path.join(dir,'a.json'),'utf8'),'new');
 }finally{fs.renameSync=real;fs.rmSync(dir,{recursive:true,force:true});}
});

test('rename gives up after bounded attempts and does not retry other errors',()=>{
 const real=fs.renameSync;let calls=0;
 try{
  fs.renameSync=()=>{calls++;const e=new Error('busy');e.code='EBUSY';throw e;};
  assert.throws(()=>Files.renameSync('a','b',3),{code:'EBUSY'});
  assert.equal(calls,3);
  calls=0;fs.renameSync=()=>{calls++;const e=new Error('missing');e.code='ENOENT';throw e;};
  assert.throws(()=>Files.renameSync('a','b'),{code:'ENOENT'});
  assert.equal(calls,1);
 }finally{fs.renameSync=real;}
});

test('log rotates past its size limit and keeps one older file',()=>{
 const dir=fs.mkdtempSync(path.join(os.tmpdir(),'fs-log-'));
 try{
  const log=path.join(dir,'bridge.log');
  for(let i=0;i<30;i++)Files.appendBounded(log,'x'.repeat(99)+'\n',1000);
  assert.ok(fs.statSync(log).size<=1000);
  assert.ok(fs.statSync(log+'.1').size<=1000);
  assert.deepEqual(fs.readdirSync(dir).sort(),['bridge.log','bridge.log.1']);
 }finally{fs.rmSync(dir,{recursive:true,force:true});}
});
