const {test}=require('node:test'),assert=require('node:assert/strict');
test('shared AI/calendar store hides archives on reads and updates; explicit archive listing stays available',async()=>{
 const {createStore}=await import('../../supabase/functions/cos-google-calendar/store.mjs');const calls=[];
 const store=createStore({url:'https://db.test',serviceKey:'test-only',fetchImpl:async(url)=>{calls.push(new URL(url));return Response.json([])}});
 for(const table of ['projects','commitments','meetings']){
  await store.list(table,'select=id');assert.equal(calls.at(-1).searchParams.get('archived_at'),'is.null');
  await store.patch(table,'id=eq.fake',{status:'open'});assert.equal(calls.at(-1).searchParams.get('archived_at'),'is.null');
  await store.list(table,'archived_at=not.is.null');assert.equal(calls.at(-1).searchParams.get('archived_at'),'not.is.null');
 }
 await store.list('participants');assert.equal(calls.at(-1).searchParams.has('archived_at'),false);
});
