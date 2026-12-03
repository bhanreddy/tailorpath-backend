import { createAssuredFixtureVerifier } from '../helpers/adminAuth.js';
import { createHmac,randomUUID } from 'node:crypto';
import request from 'supertest';
import { afterAll,beforeAll,describe,expect,it,vi } from 'vitest';
import { createApp } from '../../src/app.js';
import { verifyStreamSignature,type VideoProvider } from '../../src/integrations/video.js';
import { createTestDatabase,type TestPostgresContext } from '../helpers/pgliteDb.js';

describe('protected video lifecycle',()=>{
  let fixture:TestPostgresContext;
  let app:ReturnType<typeof createApp>;
  const owner=randomUUID(),viewer=randomUUID(),moderator=randomUUID();
  const uid='a'.repeat(32), secret='local-test-secret';
  const upload=vi.fn(async ()=>({uid,url:'https://upload.example.test/tus/fixture'}));
  const ready={state:'ready',ready:true,signedOnly:true,seconds:12,width:720,height:1280,bytes:9000};
  const adapter:VideoProvider={
    createUpload:upload,inspect:async ()=>ready,delete:async ()=>{},
    playback:async ()=>({url:'https://example.test/signed/manifest.m3u8',thumbnailUrl:'https://example.test/signed/thumbnail.jpg',
      expiresAt:new Date(Date.now()+660_000).toISOString(),format:'hls'}),
    verifyWebhook:(raw,signature)=>verifyStreamSignature(raw,signature,secret),
  };
  type Method='get'|'post'|'patch'|'delete';
  function call(method:Method,path:string,user?:string) {
    const call=request(app)[method]('/api/v1'+path);
    return user ? call.set('Authorization','Bearer '+user) : call;
  }
  const key=()=>randomUUID();
  const draft={title:'Sew a French seam',category:'stitching_tutorial',language:'en',audience:'followers',
    hashtags:['frenchseam'],confirmRights:true};
  const file={bytes:9000,mime:'video/mp4',fingerprint:'b'.repeat(64)};

  beforeAll(async ()=>{
    fixture=await createTestDatabase(async (name,pg)=>{
      if (name.startsWith('0001')) await pg.exec('CREATE ROLE tailorpath_api NOLOGIN; CREATE ROLE tailorpath_worker NOLOGIN;');
    });
    app=createApp({dbOverride:fixture.db,videoProvider:adapter,authDeps:{verifyJwt: createAssuredFixtureVerifier(fixture.db)}});
    for (const user of [owner,viewer,moderator]) {
      await fixture.db.query('INSERT INTO auth.users(id,email) VALUES($1,$2)',[user,user+'@example.test']);
      await call('get','/profile',user).expect(200);
    }
    await fixture.db.query(`INSERT INTO public.user_roles(user_id,role_id)
      SELECT $1::uuid,id FROM public.roles WHERE code='creator' UNION ALL SELECT $2::uuid,id FROM public.roles WHERE code='content_moderator'`,[owner,moderator]);
  },30_000);
  afterAll(async ()=>{ await fixture?.pg.close(); });

  it('does not leak drafts, signs eligible playback, deduplicates media and community actions, and revokes access',async ()=>{
    await call('patch','/creator/profile',viewer).send({handle:'ordinary_user',displayName:'Ordinary User'}).expect(403);
    expect((await call('get','/videos/capabilities').expect(200)).body.data.hosting).toBe(true);
    const creator=(await call('patch','/creator/profile',owner).send({handle:'sewing_room',displayName:'Sewing Room'}).expect(200)).body.data;
    const id=(await call('post','/creator/videos',owner).set('Idempotency-Key',key()).send(draft).expect(201)).body.data.id;
    const base='/creator/videos/'+id;
    const video='/videos/'+id;
    await call('get',video+'/playback').expect(404);
    const uploadKey=key();
    const start=()=>call('post',base+'/upload-session',owner).set('Idempotency-Key',uploadKey).send(file).expect(201);
    const pair=await Promise.all([start(),start()]);
    expect(pair[0]?.body.data.id).toEqual(pair[1]?.body.data.id);
    expect(upload).toHaveBeenCalledTimes(1);
    expect((await call('get',base+'/upload-session',owner).expect(200)).body.data).toMatchObject({status:'issued',fingerprint:file.fingerprint});
    await call('get',base+'/upload-session',viewer).expect(404);
    const payload=JSON.stringify({uid,status:{state:'ready'}});
    const time=Math.floor(Date.now()/1000);
    const signed='time='+time+',sig1='+createHmac('sha256',secret).update(time+'.'+payload).digest('hex');
    const webhook=()=>call('post','/webhooks/media-provider').set('Content-Type','application/json').send(payload);
    await webhook().set('Webhook-Signature',signed+'invalid').expect(401);
    expect((await webhook().set('Webhook-Signature',signed).expect(202)).body.data.accepted).toBe(true);
    expect((await webhook().set('Webhook-Signature',signed).expect(202)).body.data.accepted).toBe(false);
    const reconcile=await fixture.db.query('SELECT public.video_reconcile_media($1,$2) AS result',[uid,ready]);
    expect(reconcile.rows[0]?.result).toBe('ready');
    await call('get',base+'/preview',owner).expect(200);
    await call('get',base+'/preview',viewer).expect(404);
    await call('get',video+'/playback').expect(404);
    await call('post',base+'/submit',owner).set('Idempotency-Key',key()).expect(200);
    await call('post','/admin/content/'+id+'/approve',moderator).set('Idempotency-Key',key()).send({reason:'Reviewed fixture'}).expect(200);
    await call('get',video+'/playback').expect(404);
    await call('get',video+'/playback',viewer).expect(404);
    await call('post','/creators/'+creator.id+'/follow',viewer).expect(200);
    await call('get',video+'/playback',viewer).expect('Cache-Control','private, no-store').expect(200);
    expect((await call('get','/videos/search?q=%23frenchseam',viewer).expect(200)).body.data.items[0]?.id).toBe(id);
    expect((await call('get','/public/tutorials').expect(200)).body.data.items).toEqual([]);
    await call('post',video+'/like',viewer).expect(200);
    expect((await call('post',video+'/like',viewer).expect(200)).body.data.likes).toBe(1);
    const comment=(await call('post',video+'/comments',viewer).set('Idempotency-Key',key()).send({body:'Clear instructions'}).expect(201)).body.data.id;
    expect((await call('get',video+'/comments',viewer).expect(200)).body.data.items[0]?.id).toBe(comment);
    const alert=(await call('post','/video-reports',viewer).set('Idempotency-Key',key())
      .send({targetType:'comment',targetId:comment,reason:'spam'}).expect(201)).body.data.id;
    await call('patch','/admin/content-reports/'+alert,viewer).send({status:'action_taken',note:'Fixture'}).expect(403);
    await call('patch','/admin/content-reports/'+alert,moderator).send({status:'action_taken',note:'Fixture'}).expect(200);
    expect((await call('get',video+'/comments',viewer).expect(200)).body.data.items).toEqual([]);
    await call('patch','/videos/preferences',viewer).send({personalization:false,languages:['en'],interests:['stitching_tutorial'],
      followersVisible:false,followNotifications:false}).expect(200);
    expect((await call('get','/videos/preferences',viewer).expect(200)).body.data.personalization).toBe(false);
    const watch=key();
    await call('post',video+'/watch',viewer).send({sessionId:watch,seconds:20}).expect(404);
    await call('post',video+'/watch',viewer).send({sessionId:watch,seconds:0}).expect(200);
    await fixture.db.query("UPDATE public.video_watch_sessions SET started_at=now()-interval '5 seconds' WHERE id=$1",[watch]);
    const counted=(await call('post',video+'/watch',viewer).send({sessionId:watch,seconds:600}).expect(200)).body.data.seconds;
    expect(counted).toBeGreaterThanOrEqual(5);
    expect(counted).toBeLessThanOrEqual(12);
    expect((await call('get',base+'/analytics',owner).expect(200)).body.data.views).toBe(1);
    expect((await call('get','/videos/history',viewer).expect(200)).body.data.items[0]?.videoId).toBe(id);
    await call('delete','/videos/history',viewer).expect(200);
    expect((await call('get','/videos/history',viewer).expect(200)).body.data.items).toEqual([]);
    await call('post','/creators/'+creator.id+'/block',viewer).expect(200);
    expect((await call('get','/videos/creator-controls',viewer).expect(200)).body.data.items[0]?.action).toBe('block');
    await call('get',video+'/playback',viewer).expect(404);
    await call('post','/admin/content/'+id+'/remove',moderator).set('Idempotency-Key',key()).send({reason:'Fixture removal'}).expect(200);
    await call('get',base+'/preview',owner).expect(404);
    const job=(await fixture.db.query<{id:string}>(`UPDATE public.background_jobs SET status='dead_letter',attempts=5
      WHERE job_type='video.delete_media' AND payload->>'uid'=$1 RETURNING id`,[uid])).rows[0]!.id;
    await call('post','/admin/media/jobs/'+job+'/retry',viewer).expect(403);
    expect((await call('post','/admin/media/jobs/'+job+'/retry',moderator).expect(200)).body.data.status).toBe('queued');
    await call('post','/admin/media/jobs/'+job+'/retry',moderator).expect(404);
    const roles=await fixture.db.query(`SELECT has_table_privilege('authenticated','public.video_media','SELECT') AS assets,
      has_function_privilege('anon','public.video_watch_progress(uuid,uuid,uuid,int)','EXECUTE') AS telemetry`);
    expect(roles.rows[0]).toEqual({assets:false,telemetry:false});
  });
});
