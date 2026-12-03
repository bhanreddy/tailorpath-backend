import { createHmac } from 'node:crypto';
import { exportJWK,generateKeyPair,jwtVerify } from 'jose';
import { afterEach,describe,expect,it,vi } from 'vitest';
import { CloudflareVideo,verifyStreamSignature } from '../../src/integrations/video.js';

const uid='a'.repeat(32),keyId='b'.repeat(32),secret='unit-test-stream-webhook';
const account='c'.repeat(32), deliveryHost='customer-test.cloudflarestream.com';

afterEach(()=>vi.restoreAllMocks());

describe('Cloudflare Stream boundary',()=>{
  it('creates a one-time TUS reservation and issues a short asset-scoped signing token',async ()=>{
    const {publicKey,privateKey}=await generateKeyPair('RS256',{extractable:true});
    const keyJwk=Buffer.from(JSON.stringify(await exportJWK(privateKey))).toString('base64');
    const adapter=new CloudflareVideo({account,apiToken:'fixture-api-token',deliveryHost,keyId,keyJwk,webhookSecret:secret});
    const expiresAt=new Date(Date.now()+600_000).toISOString();
    const fetchMock=vi.spyOn(globalThis,'fetch').mockResolvedValue(new Response(null,{status:201,headers:{
      'stream-media-id':uid,location:'https://upload.videodelivery.net/tus/short-credential',
    }}));
    await expect(adapter.createUpload({bytes:9_000,expiresAt,maxSeconds:90,creatorId:'test',sessionId:'reservation'}))
      .resolves.toEqual({uid,url:'https://upload.videodelivery.net/tus/short-credential'});
    expect(fetchMock).toHaveBeenCalledWith('https://api.cloudflare.com/client/v4/accounts/'+account+'/stream?direct_user=true',
      expect.objectContaining({method:'POST',redirect:'error',headers:expect.objectContaining({
        'Tus-Resumable':'1.0.0','Upload-Length':'9000','Upload-Metadata':expect.stringContaining('requiresignedurls'),
      })}));
    const playback=await adapter.playback(uid);
    const path=new URL(playback.url);
    expect(path.hostname).toBe(deliveryHost);
    const token=path.pathname.split('/')[1]!;
    const verified=await jwtVerify(token,publicKey,{subject:uid,algorithms:['RS256']});
    expect(verified.protectedHeader.kid).toBe(keyId);
    expect(verified.payload.kid).toBe(keyId);
    expect(verified.payload.exp).toBeGreaterThan(Date.now()/1000+640);
    expect(verified.payload.exp).toBeLessThanOrEqual(Date.now()/1000+660);
    expect(fetchMock).toHaveBeenCalledTimes(1);
    fetchMock.mockResolvedValueOnce(new Response(null,{status:201,headers:{
      'stream-media-id':uid,location:'https://cloudflarestream.com.example.test/unsafe',
    }}));
    await expect(adapter.createUpload({bytes:1,expiresAt,maxSeconds:90,creatorId:'test',sessionId:'other'}))
      .rejects.toThrow('invalid upload destination');
  });

  it('rejects changed bytes and replay outside the accepted webhook window',()=>{
    const body=Buffer.from('{"uid":"'+uid+'","status":{"state":"ready"}}');
    const time=1723857293;
    const signature='time='+time+',sig1='+createHmac('sha256',secret).update(time+'.').update(body).digest('hex');
    expect(verifyStreamSignature(body,signature,secret,time+20)).toBe(true);
    expect(verifyStreamSignature(body,signature,secret,time+301)).toBe(false);
    expect(verifyStreamSignature(Buffer.concat([body,Buffer.from(' ')]),signature,secret,time)).toBe(false);
  });
});
