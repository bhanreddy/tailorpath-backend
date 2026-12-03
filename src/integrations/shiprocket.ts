import { z } from 'zod';
import { env } from '../config/env.js';
import { ServiceUnavailableError } from '../core/errors.js';

const statusSchema=z.object({
  tracking_data:z.object({ shipment_track:z.array(z.object({
    awb_code:z.union([z.string(),z.number()]).transform(String),
    current_status_id:z.coerce.number().int().optional(),
    current_status:z.string().optional(),
  })).default([]) }),
});
const publishedStatus:Record<string,number>={
  DELIVERED:7,'RTO DELIVERED':10,'OUT FOR DELIVERY':17,UNDELIVERED:21,
};
const base='https://apiv2.shiprocket.in/v1/external';

class ShiprocketTracking {
  private session:Promise<{ value:string;expiresAt:number }>|null=null;
  constructor(private email:string,private password:string) {}

  private async request(path:string,options:RequestInit={}) {
    const response=await fetch(base+path,{ ...options,redirect:'error',signal:AbortSignal.timeout(8000) });
    if (response.status===401 && path!=='/auth/login') this.session=null;
    if (!response.ok) throw new ServiceUnavailableError('Shiprocket could not verify the shipment.');
    return response.json() as Promise<unknown>;
  }

  private async token() {
    if (this.session) {
      const prior=await this.session;
      if (prior.expiresAt>Date.now()) return prior.value;
    }
    this.session=this.request('/auth/login',{ method:'POST',headers:{ 'Content-Type':'application/json' },
      body:JSON.stringify({ email:this.email,password:this.password }) }).then((body)=>{
        const { token }=z.object({ token:z.string().min(1) }).parse(body);
        return { value:token,expiresAt:Date.now()+30*60_000 };
      }).catch((error:unknown)=>{ this.session=null;throw error; });
    return (await this.session).value;
  }

  async status(awb:string) {
    try {
      const token=await this.token();
      const result=statusSchema.parse(await this.request('/courier/track/awb/'+encodeURIComponent(awb),
        { headers:{ Authorization:'Bearer '+token,Accept:'application/json' } }));
      const match=result.tracking_data.shipment_track.find((record)=>record.awb_code===awb);
      if (!match) throw new Error('The response did not contain the requested AWB.');
      return match.current_status_id ?? publishedStatus[match.current_status?.trim().toUpperCase() ?? ''] ?? null;
    } catch {
      throw new ServiceUnavailableError('Shiprocket could not verify the shipment.');
    }
  }
}

export const shiprocketTracking=env.LOGISTICS_PROVIDER==='shiprocket' && env.SHIPROCKET_EMAIL && env.SHIPROCKET_PASSWORD
  ? new ShiprocketTracking(env.SHIPROCKET_EMAIL,env.SHIPROCKET_PASSWORD) : null;
