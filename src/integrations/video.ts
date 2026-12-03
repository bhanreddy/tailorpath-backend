import { createHmac,timingSafeEqual } from 'node:crypto';
import { importJWK,SignJWT } from 'jose';
import { z } from 'zod';
import { env } from '../config/env.js';
import { ServiceUnavailableError } from '../core/errors.js';

export const providerUid=z.string().regex(/^[a-f0-9]{32}$/i);
const details=z.object({
  uid:providerUid,status:z.object({state:z.string()}),readyToStream:z.boolean(),
  requireSignedURLs:z.boolean().optional(),duration:z.number().nonnegative().nullish(),
  size:z.number().int().nonnegative().nullish(),input:z.object({width:z.number().int(),height:z.number().int()}).nullish(),
});

export type VideoMediaState={state:string;ready?:boolean;signedOnly?:boolean;seconds?:number|null;
  width?:number|null;height?:number|null;bytes?:number|null};
export interface VideoProvider {
  createUpload(input:{bytes:number;expiresAt:string;maxSeconds:number;creatorId:string;sessionId:string}):Promise<{uid:string;url:string}>;
  inspect(uid:string):Promise<VideoMediaState>;
  delete(uid:string):Promise<void>;
  playback(uid:string):Promise<{url:string;thumbnailUrl:string;embedUrl?:string;expiresAt:string;format:'hls'|'progressive'}>;
  verifyWebhook(raw:Buffer,signature:string):boolean;
}

const base64=(value:string)=>Buffer.from(value).toString('base64');

export function verifyStreamSignature(body:Buffer,header:string,secret:string,now=Math.floor(Date.now()/1000)) {
  // Stream signs the timestamp and the original bytes together.
  const token=/^time=(\d{1,13}),\s*sig1=([a-f\d]{64})$/i.exec(header.trim());
  if (!token || Math.abs(now-Number(token[1]))>300) return false;
  const expected=createHmac('sha256',secret).update(token[1]!+'.').update(body).digest();
  return timingSafeEqual(expected,Buffer.from(token[2]!,'hex'));
}

export class CloudflareVideo implements VideoProvider {
  private readonly base:string;
  private signingKey?:ReturnType<typeof importJWK>;
  constructor(private readonly config:{
    account:string;apiToken:string;deliveryHost:string;keyId:string;keyJwk:string;webhookSecret:string;
  }) {
    this.base='https://api.cloudflare.com/client/v4/accounts/'+config.account+'/stream';
  }

  private async request(path:string,init:RequestInit={}) {
    try {
      const response=await fetch(this.base+path,{...init,redirect:'error',signal:AbortSignal.timeout(8_000),
        headers:{...init.headers,Authorization:'Bearer '+this.config.apiToken}});
      if (!response.ok && response.status!==404) throw new Error('Provider rejected the operation.');
      return response;
    } catch {
      // Never include a signed URL, Authorization header or provider response in application logs.
      throw new ServiceUnavailableError('Video provider is temporarily unavailable.');
    }
  }

  async createUpload({bytes,expiresAt,maxSeconds,creatorId,sessionId}:Parameters<VideoProvider['createUpload']>[0]) {
    const response=await this.request('?direct_user=true',{method:'POST',headers:{
      'Tus-Resumable':'1.0.0','Upload-Length':String(bytes),'Upload-Creator':creatorId,
      'Upload-Metadata':['name '+base64(sessionId),'requiresignedurls','maxDurationSeconds '+base64(String(maxSeconds)),
        'expiry '+base64(new Date(expiresAt).toISOString())].join(','),
    }});
    const uid=providerUid.safeParse(response.headers.get('stream-media-id'));
    const url=response.headers.get('location');
    if (!response.ok || !uid.success || !url || !URL.canParse(url)) {
      throw new ServiceUnavailableError('Video provider did not issue a recoverable upload session.');
    }
    const target=new URL(url);
    const trusted=target.hostname==='upload.videodelivery.net' || target.hostname.endsWith('.cloudflarestream.com')
      || target.hostname==='upload.cloudflarestream.com';
    if (target.protocol!=='https:' || target.username || target.password || target.port || !trusted) {
      throw new ServiceUnavailableError('Video provider returned an invalid upload destination.');
    }
    return {uid:uid.data,url};
  }

  async inspect(uid:string):Promise<VideoMediaState> {
    const response=await this.request('/'+providerUid.parse(uid));
    if (response.status===404) return {state:'missing'};
    const parsed=z.object({success:z.literal(true),result:details}).safeParse(await response.json().catch(()=>null));
    if (!parsed.success || parsed.data.result.uid!==uid) throw new ServiceUnavailableError('Video status could not be verified.');
    const video=parsed.data.result;
    return {state:video.status.state,ready:video.readyToStream,signedOnly:video.requireSignedURLs,
      seconds:video.duration,width:video.input?.width,height:video.input?.height,bytes:video.size};
  }

  async delete(uid:string) {
    await this.request('/'+providerUid.parse(uid),{method:'DELETE'});
  }

  async playback(uid:string) {
    try {
      const subject=providerUid.parse(uid);
      const seconds=Math.floor(Date.now()/1000)+660;
      this.signingKey??=importJWK(JSON.parse(Buffer.from(this.config.keyJwk,'base64').toString('utf8')),'RS256');
      const token=await new SignJWT({kid:this.config.keyId}).setProtectedHeader({alg:'RS256',kid:this.config.keyId})
        .setSubject(subject).setExpirationTime(seconds).sign(await this.signingKey);
      const root='https://'+this.config.deliveryHost+'/'+token;
      return {url:root+'/manifest/video.m3u8',thumbnailUrl:root+'/thumbnails/thumbnail.jpg?height=480',
        embedUrl:root+'/iframe',expiresAt:new Date(seconds*1000).toISOString(),format:'hls' as const};
    } catch {
      throw new ServiceUnavailableError('Signed video playback is unavailable.');
    }
  }

  verifyWebhook(raw:Buffer,signature:string) { return verifyStreamSignature(raw,signature,this.config.webhookSecret); }
}

export const configuredVideoProvider:VideoProvider|null=
  env.VIDEO_PROVIDER==='cloudflare' && env.STREAM_ACCOUNT_ID && env.STREAM_API_TOKEN && env.STREAM_DELIVERY_HOST &&
  env.STREAM_SIGNING_KEY_ID && env.STREAM_SIGNING_JWK_B64 && env.STREAM_WEBHOOK_SECRET
    ? new CloudflareVideo({account:env.STREAM_ACCOUNT_ID,apiToken:env.STREAM_API_TOKEN,deliveryHost:env.STREAM_DELIVERY_HOST,
      keyId:env.STREAM_SIGNING_KEY_ID,keyJwk:env.STREAM_SIGNING_JWK_B64,webhookSecret:env.STREAM_WEBHOOK_SECRET}) : null;
