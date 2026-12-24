type Policy = {uuid:string;planId:string;revision:number;quotaEpoch:number;expiresAt:string;enabled:boolean;clientIpLimit:number;deviceLimit:number;bandwidthLimitBytes:number};
type Lease = {id:string;sessionId:string;generation:number;expiresAt:number;byteBudget:number;revision:number};
export type State = {policy:Policy;used:number;ip:string;leases:Lease[];nonces:Record<string,number>};
type Body=Record<string,unknown>;
const positive=(n:unknown):n is number=>typeof n==="number"&&Number.isSafeInteger(n)&&n>0;
export function apply(old:State|undefined,b:Body,uuid:string):State|null {
  const trial=b.planId==="trial";
  if(b.uuid!==uuid||typeof b.planId!=="string"||!["trial","14d","1m","3m"].includes(b.planId)||
    !positive(b.revision)||!positive(b.quotaEpoch)||typeof b.enabled!=="boolean"||
    typeof b.expiresAt!=="string"||!Number.isFinite(Date.parse(b.expiresAt))||new Date(b.expiresAt).toISOString()!==b.expiresAt||
    b.deviceLimit!==64||b.clientIpLimit!==(trial?1:0)||b.bandwidthLimitBytes!==(trial?30000000000:0))return null;
  const policy:Policy={uuid,planId:b.planId,revision:b.revision,quotaEpoch:b.quotaEpoch,expiresAt:b.expiresAt,enabled:b.enabled,
    deviceLimit:64,clientIpLimit:trial?1:0,bandwidthLimitBytes:trial?30000000000:0};
  if(old){
    const prev=old.policy;
    if(policy.revision===prev.revision)return JSON.stringify(prev)===JSON.stringify(policy)?old:null;
    if(policy.revision<prev.revision||policy.quotaEpoch<prev.quotaEpoch)return null;
    if(policy.quotaEpoch===prev.quotaEpoch){
      if(policy.planId!==prev.planId||policy.expiresAt!==prev.expiresAt)return null;
      return {...old,policy};
    }
  }
  return {policy,used:0,ip:"",leases:[],nonces:old?.nonces??{}};
}
const enc=new TextEncoder();
async function digest(text:string){
  return Array.from(new Uint8Array(await crypto.subtle.digest("SHA-256",enc.encode(text))),n=>n.toString(16).padStart(2,"0")).join("");
}
export async function authenticate(r:Request,secret:string,body:string,now:number):Promise<string|null>{
  const h=r.headers,ts=h.get("X-PNCAM-Worker-Timestamp")??"",nonce=h.get("X-PNCAM-Worker-Nonce")??"",sig=h.get("X-PNCAM-Worker-Signature")??"";
  if(secret.trim().length<32||!/^\d{10}$/.test(ts)||Math.abs(Number(ts)-now)>30||!/^[a-f0-9]{48}$/.test(nonce)||!/^[\w-]{43}$/.test(sig))return null;
  const hash=await digest(body);
  if(hash!==h.get("X-PNCAM-Worker-Content-SHA256"))return null;
  const key=await crypto.subtle.importKey("raw",enc.encode(secret),{name:"HMAC",hash:"SHA-256"},false,["verify"]);
  const bytes=Uint8Array.from(atob(sig.replace(/-/g,"+").replace(/_/g,"/")+"="),c=>c.charCodeAt(0));
  const message=["pn-worker-v1","POST",new URL(r.url).pathname,ts,nonce,hash].join("\n");
  return await crypto.subtle.verify("HMAC",key,bytes,enc.encode(message))?nonce:null;
}
export function admit(s:State,b:Body,nonce:string,now:number,id?:string,op?:string):Lease|true|null{
  const p=s.policy;
  for(const [key,end] of Object.entries(s.nonces))if(end<=now)delete s.nonces[key];
  if(s.nonces[nonce]||Object.keys(s.nonces).length>=768)return null;
  s.nonces[nonce]=now+61;
  // Budgets are charged before issuance. Lost or expired leases receive no refund.
  s.leases=s.leases.filter(l=>l.expiresAt>now);
  const sessionId=b.sessionId;
  if(typeof sessionId!=="string"||!/^[\w-]{16,128}$/.test(sessionId))return null;
  let generation=1;
  if(id){
    const l=s.leases.find(x=>x.id===id&&x.sessionId===sessionId&&x.generation===b.generation);
    const up=b.uploadedBytes,down=b.downloadedBytes;
    if(!l||typeof up!=="number"||typeof down!=="number"||!Number.isSafeInteger(up)||!Number.isSafeInteger(down)||up<0||down<0||up+down>l.byteBudget)return null;
    s.used-=l.byteBudget-up-down;
    s.leases=s.leases.filter(x=>x!==l);
    if(op==="release")return true;
    if(l.revision!==p.revision)return null;
    generation=l.generation+1;
  }else if(s.leases.some(x=>x.sessionId===sessionId))return null;
  const expiresAt=Math.min(now+30,Math.floor(Date.parse(p.expiresAt)/1000));
  const byteBudget=Math.min(4194304,(p.bandwidthLimitBytes||Number.MAX_SAFE_INTEGER)-s.used);
  if(!p.enabled||expiresAt<=now||byteBudget<=0||s.leases.length>=p.deviceLimit)return null;
  if(!id){
    const ip=b.clientIp;
    if(typeof ip!=="string"||ip.length>64||!ip||!/^[a-f0-9:.]+$/i.test(ip))return null;
    let canonical:string;
    try{canonical=new URL("https://"+(ip.includes(":")?"["+ip+"]":ip)).hostname;}catch{return null;}
    if(!ip.includes(":")&&!/^\d+\.\d+\.\d+\.\d+$/.test(ip))return null;
    if(p.clientIpLimit&&s.ip&&canonical!==s.ip)return null;
    if(p.clientIpLimit)s.ip=canonical;
  }
  const lease={sessionId,id:id??p.uuid+"_"+crypto.randomUUID(),generation,expiresAt,byteBudget,revision:p.revision};
  s.used+=byteBudget;s.leases.push(lease);return lease;
}
export async function internal(r:Request,env:{PROVISION_TOKEN?:string;ADMISSION_SECRET?:string},ctx:DurableObjectState,legacy:()=>Promise<Record<string,unknown>>){
  const fail=(status:number)=>new Response(null,{status});
  const url=new URL(r.url),path=url.pathname;
  const put=path.match(/^\/internal\/v1\/entitlements\/([a-f0-9-]{36})$/);
  const session=path.match(/^\/internal\/v1\/worker\/leases(?:\/([a-f0-9-]{36}_[a-f0-9-]{36})\/(renew|release))?$/);
  if(url.search||!(put&&r.method==="PUT"||session&&r.method==="POST"))return fail(404);
  const token=env.PROVISION_TOKEN??"",secret=env.ADMISSION_SECRET??"";
  if(put&&(token.trim().length<32||token===secret||await digest(r.headers.get("Authorization")??"")!==await digest("Bearer "+token)))return fail(401);
  if(!r.body)return fail(400);
  const reader=r.body.getReader(),decoder=new TextDecoder("utf-8",{fatal:true,ignoreBOM:true});
  let raw="",size=0,b:Body;
  try{
    for(;;){const part=await reader.read();if(part.done)break;
      size+=part.value.length;if(size>4096){await reader.cancel();return fail(413);}
      raw+=decoder.decode(part.value,{stream:true});
    }
    raw+=decoder.decode();b=JSON.parse(raw);
    if(!b||typeof b!=="object"||Array.isArray(b))return fail(400);
  }catch{return fail(400);}
  const nonce=put?"":await authenticate(r,secret,raw,Math.floor(Date.now()/1000));
  if(!put&&!nonce)return fail(401);
  const uuid=put?.[1]??session?.[1]?.slice(0,36)??b.uuid;
  if(typeof uuid!=="string"||!/^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/.test(uuid))return fail(400);
  return ctx.blockConcurrencyWhile(async()=>{
    const key="managed:"+uuid;
    const old=await ctx.storage.get<State>(key);
    if(put){
      if((await legacy())[uuid])return fail(409);
      const next=apply(old,b,uuid);
      if(!next)return fail(409);
      if(next!==old)await ctx.storage.put(key,next);
      return Response.json({uuid,revision:next.policy.revision,applied:true});
    }
    if(!old||!nonce)return fail(403);
    const result=admit(old,b,nonce,Math.floor(Date.now()/1000),session?.[1],session?.[2]);
    await ctx.storage.put(key,old);
    return result===true?fail(204):result?Response.json(result):fail(403);
  });
}
