import {it,expect} from "vitest";
import {apply,admit} from "../src/authority";
const uuid="00000000-0000-4000-8000-000000000001";
const policy={uuid,planId:"trial",revision:1,quotaEpoch:1,enabled:true,expiresAt:new Date(1800000100000).toISOString(),deviceLimit:64,clientIpLimit:1,bandwidthLimitBytes:30000000000};
const input={sessionId:"abcdefghijklmnop",clientIp:"203.0.113.1"};
it("preserves trial IP and quota on replay, rejects stale grants and resets on upgrade",()=>{
 const s=apply(undefined,policy,uuid)!;
 s.ip=input.clientIp;s.used=123;
 expect(apply(s,policy,uuid)).toBe(s);
 expect(apply(s,{...policy,enabled:false},uuid)).toBeNull();
 const suspended=apply(s,{...policy,revision:2,enabled:false},uuid)!;
 expect(apply(suspended,policy,uuid)).toBeNull();
 expect(admit(suspended,input,"a",1800000000)).toBeNull();
 const paid=apply(suspended,{...policy,revision:3,quotaEpoch:2,planId:"1m",clientIpLimit:0,bandwidthLimitBytes:0},uuid)!;
 expect(paid.used).toBe(0);expect(paid.ip).toBe("");
});
it("reserves the remaining bytes once across concurrent sessions and rejects replays",()=>{
 const s=apply(undefined,policy,uuid)!;s.used=29999999990;
 const l=admit(s,input,"a",1800000000);
 if(!l||l===true)throw Error("missing lease");
 expect(l.byteBudget).toBe(10);
 expect(admit(s,{...input,sessionId:"another-session-id"},"b",1800000000)).toBeNull();
 const usage={...input,generation:1,uploadedBytes:3,downloadedBytes:1};
 expect(admit(s,usage,"c",1800000001,l.id,"release")).toBe(true);
 expect(s.used).toBe(29999999994);
 expect(admit(s,input,"a",1800000002)).toBeNull();
 expect(admit(s,{...input,clientIp:"203.0.113.2"},"d",1800000002)).toBeNull();
 expect(admit(s,input,"e",1800000100)).toBeNull();
});
