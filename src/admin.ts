export const ADMIN_HTML = String.raw`<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>VLESS Control Panel</title>
<style>
:root{color-scheme:dark;--bg:#0b1020;--panel:#131c31;--line:#263653;--muted:#9aabc5;--text:#edf4ff;--accent:#68a7ff;--danger:#ff7474;--good:#58d6a0}
*{box-sizing:border-box}body{margin:0;background:radial-gradient(900px 500px at 10% -10%,#1c3154,transparent),var(--bg);color:var(--text);font:15px/1.5 Inter,system-ui,Segoe UI,sans-serif}
main{max-width:1120px;margin:0 auto;padding:32px 20px 60px}.top{display:flex;justify-content:space-between;align-items:center;gap:16px;flex-wrap:wrap}h1{margin:0;font-size:26px}h2{font-size:17px;margin:0 0 16px}.muted,.hint{color:var(--muted)}.panel{background:rgba(19,28,49,.94);border:1px solid var(--line);border-radius:16px;padding:20px;margin-top:18px;box-shadow:0 12px 36px #0003}
.grid{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:12px;margin-top:20px}.stat{background:var(--panel);border:1px solid var(--line);border-radius:13px;padding:16px}.stat b{display:block;font-size:24px;margin-top:4px}.row{display:flex;gap:10px;align-items:end;flex-wrap:wrap}.field{display:flex;flex-direction:column;gap:6px;flex:1;min-width:160px}label{font-size:13px;color:var(--muted)}input{width:100%;border:1px solid var(--line);background:#0b1427;color:var(--text);padding:11px 12px;border-radius:9px;font:inherit}button{border:1px solid #4776b8;background:#23518a;color:white;padding:10px 14px;border-radius:9px;font:600 14px inherit;cursor:pointer}button.secondary{background:#1a2942;border-color:var(--line)}button.danger{background:#592a38;border-color:#8d4055}button:disabled{opacity:.5;cursor:wait}.status{font-size:13px;color:var(--muted);min-height:20px;margin-top:8px}.table-wrap{overflow-x:auto}table{width:100%;border-collapse:collapse;min-width:820px}th,td{text-align:left;padding:12px 10px;border-bottom:1px solid var(--line);vertical-align:middle}th{font-size:12px;color:var(--muted);font-weight:600}.uuid{font:12px ui-monospace,Consolas,monospace;word-break:break-all;max-width:220px}.actions{display:flex;gap:6px;flex-wrap:wrap}.actions button{padding:7px 9px;font-size:12px}.pill{display:inline-block;padding:3px 8px;border-radius:99px;background:#203d36;color:var(--good);font-size:12px}.pill.off{background:#402632;color:#ff9aa6}.hidden{display:none}.login{max-width:560px}.hint{font-size:13px;margin-top:8px}
@media(max-width:760px){main{padding:22px 12px}.grid{grid-template-columns:repeat(2,minmax(0,1fr))}.panel{padding:15px}.stat b{font-size:20px}}
</style>
</head>
<body><main>
<header class="top"><div><div class="muted">CLOUDFLARE CONTAINERS · VLESS</div><h1>Control panel</h1><div class="muted">Manage client UUIDs, concurrent devices and bandwidth.</div></div><button class="secondary" id="refresh">Refresh</button></header>
<section class="panel login" id="login"><h2>Admin authentication</h2><div class="field"><label for="token">ADMIN_TOKEN secret</label><input id="token" type="password" autocomplete="current-password" placeholder="Paste your admin token"></div><div class="row" style="margin-top:12px"><button id="connect">Connect</button><button class="secondary" id="forget">Forget token</button></div><div class="hint">The token is kept only in this browser tab session. It is not embedded in the page.</div><div class="status" id="loginStatus"></div></section>
<div id="app" class="hidden">
<section class="grid">
<div class="stat"><span class="muted">Accounts</span><b id="accounts">—</b></div>
<div class="stat"><span class="muted">Enabled</span><b id="enabled">—</b></div><div class="stat"><span class="muted">Active connections</span><b id="active">—</b></div>
<div class="stat"><span class="muted">Upload</span><b id="upload">—</b></div>
<div class="stat"><span class="muted">Download</span><b id="download">—</b></div>
</section>
<section class="panel"><h2>Create client</h2><form id="createForm" class="row"><div class="field"><label for="name">Client name</label><input id="name" maxlength="80" required placeholder="e.g. Phone - User 01"></div><div class="field" style="max-width:180px"><label for="devices">Concurrent device limit</label><input id="devices" type="number" min="1" max="100" value="1" required></div><button type="submit">Create UUID</button></form><div class="status" id="createStatus"></div></section>
<section class="panel"><div class="top"><h2>Client accounts</h2><span class="muted" id="serverState">Checking server…</span></div><div class="table-wrap"><table><thead><tr><th>Client</th><th>UUID</th><th>Active / limit</th><th>Upload</th><th>Download</th><th>Status</th><th>Actions</th></tr></thead><tbody id="users"><tr><td colspan="7" class="muted">Connect to load accounts.</td></tr></tbody></table></div><div class="hint">Device limit counts simultaneous active VLESS connections, not a permanent hardware fingerprint. Usage is collected from the running container every ~30 seconds; a sudden container restart can lose the last uncollected interval.</div></section>
</div>
</main>
<script>
const $=id=>document.getElementById(id);let token=sessionStorage.getItem("vless-admin-token")||"";
$("token").value=token;
const auth=()=>({Authorization:"Bearer "+token,"Content-Type":"application/json"});
const bytes=n=>{n=Number(n)||0;const u=["B","KB","MB","GB","TB"];let i=0;while(n>=1024&&i<u.length-1){n/=1024;i++}return n.toFixed(i?2:0)+" "+u[i]};
const esc=s=>String(s??"").replace(/[&<>"']/g,c=>({"&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;"}[c]));
async function api(path,options={}){const r=await fetch("/api/admin"+path,{...options,headers:{...auth(),...(options.headers||{})}});let data={};try{data=await r.json()}catch{}if(!r.ok)throw new Error(data.error||"Request failed ("+r.status+")");return data}
function setStatus(id,msg){$(id).textContent=msg}
async function load(){try{const [u,s]=await Promise.all([api("/users"),api("/stats")]);$("accounts").textContent=s.accounts;$("enabled").textContent=s.enabled;$("active").textContent=s.activeConnections;$("upload").textContent=bytes(s.uploadBytes);$("download").textContent=bytes(s.downloadBytes);$("serverState").textContent=s.containerRunning?"Container running":"Container stopped";$("users").innerHTML=u.users.length?u.users.map(x=>'<tr><td><b>'+esc(x.name)+'</b><div class="muted">'+esc(x.id.slice(0,8))+'</div></td><td><div class="uuid">'+esc(x.uuid)+'</div><button class="secondary" onclick="copyUUID(\''+esc(x.uuid)+'\')">Copy UUID</button></td><td><div>'+x.activeDevices+' / '+x.maxDevices+'</div><input aria-label="Device limit" type="number" min="1" max="100" value="'+x.maxDevices+'" style="width:76px" id="dev-'+esc(x.id)+'"></td><td>'+bytes(x.uploadBytes)+'</td><td>'+bytes(x.downloadBytes)+'</td><td><span class="pill '+(x.enabled?"":"off")+'">'+(x.enabled?"Enabled":"Disabled")+'</span></td><td><div class="actions"><button onclick="saveUser(\''+esc(x.id)+'\')">Save</button><button class="secondary" onclick="toggleUser(\''+esc(x.id)+'\','+(!x.enabled)+')">'+(x.enabled?"Disable":"Enable")+'</button><button class="secondary" onclick="rotateUser(\''+esc(x.id)+'\')">Rotate</button><button class="danger" onclick="deleteUser(\''+esc(x.id)+'\')">Delete</button></div></td></tr>').join(""):'<tr><td colspan="7" class="muted">No clients yet. Create your first UUID above.</td></tr>';$("login").classList.add("hidden");$("app").classList.remove("hidden")}catch(e){$("app").classList.add("hidden");$("login").classList.remove("hidden");setStatus("loginStatus",e.message)}}
window.copyUUID=async uuid=>{await navigator.clipboard.writeText(uuid);alert("UUID copied")};
window.saveUser=async id=>{try{await api("/users/"+id,{method:"PATCH",body:JSON.stringify({maxDevices:Number($("dev-"+id).value)})});await load()}catch(e){alert(e.message)}};
window.toggleUser=async(id,enabled)=>{try{await api("/users/"+id,{method:"PATCH",body:JSON.stringify({enabled})});await load()}catch(e){alert(e.message)}};
window.rotateUser=async id=>{if(!confirm("Rotate this UUID? Existing client configurations will stop working."))return;try{await api("/rotate",{method:"POST",body:JSON.stringify({id})});await load()}catch(e){alert(e.message)}};
window.deleteUser=async id=>{if(!confirm("Delete this client and revoke its UUID?"))return;try{await api("/users/"+id,{method:"DELETE"});await load()}catch(e){alert(e.message)}};
$("connect").onclick=async()=>{token=$("token").value.trim();sessionStorage.setItem("vless-admin-token",token);await load()};
$("forget").onclick=()=>{token="";sessionStorage.removeItem("vless-admin-token");$("token").value="";$("app").classList.add("hidden");$("login").classList.remove("hidden");setStatus("loginStatus","Token cleared")};
$("refresh").onclick=load;
$("createForm").onsubmit=async e=>{e.preventDefault();setStatus("createStatus","Creating…");try{const result=await api("/users",{method:"POST",body:JSON.stringify({name:$("name").value,maxDevices:Number($("devices").value)})});setStatus("createStatus","Created UUID: "+result.user.uuid+" (copy it now or use Copy UUID in the table).");$("name").value="";await load()}catch(err){setStatus("createStatus",err.message)}};
if(token)load();
</script></body></html>`;
