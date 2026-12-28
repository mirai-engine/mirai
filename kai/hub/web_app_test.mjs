// Run with node --test kai/hub/web_app_test.mjs. Exercise the embedded script
// with in-memory UI and WebAuthn adapters. No network or browser is needed.
import assert from 'node:assert/strict'
import {readFileSync} from 'node:fs'
import {test} from 'node:test'
import vm from 'node:vm'

const html=readFileSync(new URL('web_app.html',import.meta.url),'utf8')
const script=html.split('<script>')[1].split('</script>')[0].replace(/\nboot\(\)\s*$/,'')
function app({hash='',confirm=()=>true,live=false}={}){
  const user={id:'1',handle:'ivy',devices:[],passkeys:[{id:'AQ',name:'Phone',added_at:0}]}
  const state={user,sessions_count:2,has_recovery_code:false}
  const modal={
    addEventListener(name,fn){this[name]=fn},
    querySelector(selector){return selector.includes('cancel')?{remove(){modal.closeRemoved=true}}:null},
    showModal(){this.open=true},close(){this.open=false},replaceChildren(){this.innerHTML=''}
  }
  const devices={focus(){this.focused=true},scrollIntoView(){this.visible=true}}
  const page={},pairStatus={},storage=new Map()
  const location={hash,pathname:'/',search:'',assign(url){this.redirect=url}}
  const history={pushState(...args){this.replaceState(...args)},replaceState(state,title,path){
    const url=new URL(path,'https://kai.test')
    location.hash=url.hash
    location.pathname=url.pathname
    location.search=url.search
  }}
  const context=vm.createContext({
    location,history,confirm,state,atob,btoa,URLSearchParams,clearTimeout,scrollTo(){},
    sessionStorage:{getItem:k=>storage.get(k),setItem:(k,v)=>storage.set(k,v),removeItem:k=>storage.delete(k)},
    localStorage:{getItem(){}},window:{addEventListener(name,fn){this[name]=fn},PublicKeyCredential:{}},
    navigator:{userAgent:'test',credentials:{
      async get({publicKey}){
        assert.equal(publicKey.allowCredentials[0].id[0],1)
        return {rawId:new Uint8Array([1]),response:{}}
      }
    }},
    document:{body:{classList:{toggle(){},contains(){return false}}},addEventListener(){},querySelector(selector){
      if(selector==='#app')return page
      if(selector==='#pair-status'&&page.innerHTML?.includes('id="pair-status"'))return pairStatus
      if(selector==='#dialog')return modal
      if(selector==='#devices')return devices
      if(selector==='#recovery')return modal.innerHTML?.includes('id="recovery"')
      return null
    }}
  })
  vm.runInContext(script+'\nme=state;toast=()=>{}'+(live?'':';go=()=>{};render=async()=>{}'),context)
  return {context,modal,state,devices,location,storage,page,click:a=>context.action({dataset:{a}})}
}

test('a token link signs in only after its account is shown and confirmed',async()=>{
  for(const current of [null,'ivy','ana']){
    for(const accept of [true,false]){
      const {context,modal,state,location,click}=app({hash:'#token=test'})
      if(current)state.user.handle=current
      else state.user=undefined
      const calls=[]
      context.request=async(path,method,body)=>{
        assert.equal(location.hash,'')
        calls.push([path,method,body?.token])
        return path.endsWith('/preview')?{handle:'ivy',name:'Ivy <b>'}:state
      }
      await context.boot()
      // Nothing was redeemed, signed in or not.
      assert.deepEqual(calls,[['/auth/redeem/preview','POST','test']])
      assert.ok(modal.open)
      assert.match(modal.innerHTML,/Entrar como @ivy/)
      assert.equal(modal.innerHTML.includes('Vas a cerrar la sesión de <b>@ana</b>'),current==='ana')
      await click(accept?'redeem-token':'cancel')
      assert.deepEqual(calls.slice(1),accept?[['/auth/redeem','POST','test']]:[])
      assert.equal(modal.open,false)
    }
  }
})

test('a token that expired says so and opens nothing',async()=>{
  const {context,modal}=app({hash:'#token=test'})
  let said=''
  context.toast=text=>said=text
  context.request=async()=>{throw Object.assign(Error('Invalid'),{status:401})}
  await context.boot()
  assert.match(said,/venció.*kai login --web/)
  assert.ok(!modal.open)
})

test('a pasted token is confirmed as a link is',async()=>{
  const {context,modal}=app()
  context.FormData=class{*[Symbol.iterator](){yield ['token',' https://kai.test/#token=abc ']}}
  const calls=[]
  context.request=async(path,method,body)=>{calls.push([path,body.token]);return {handle:'ana',name:'Ana'}}
  await context.submit({id:'login'})
  assert.deepEqual(calls,[['/auth/redeem/preview','abc']])
  assert.match(modal.innerHTML,/Entrar como @ana/)
})

test('empty directory, login and signup offer passkeys and no browser pairing',()=>{
  const {context,modal,state}=app()
  state.repos=[]
  state.authenticated=false
  const guest=context.home()
  assert.match(guest,/data-a="passkey".*data-a="signup"/s)
  assert.doesNotMatch(guest,/id="search"/)
  for(const open of [()=>context.login(),()=>context.registerForm(false)]){
    open()
    assert.match(modal.innerHTML,/Usar huella .*Touch ID, Windows Hello/s)
  }
  assert.match(modal.innerHTML,/minlength="3" maxlength="24" pattern="\[A-Za-z\]\[A-Za-z0-9_\\-\]\*"/)
  assert.doesNotMatch(html,/web-pair|device\/start|device\/poll|\bQR\b/)
  state.authenticated=true
  assert.match(context.home(),/data-a="new-repo".*kai push.*kai clone/s)
})

test('approving a device asks for its code when the request comes from another network',async()=>{
  for(const other of [false,true]){
    const {context,state,click}=app()
    const calls=[]
    context.FormData=class{*[Symbol.iterator](){yield ['code','K7PM-4XTQ'];yield ['confirm_code',' k7pm4xtq ']}}
    context.request=async(path,method,body)=>{
      calls.push([path,body&&{...body}])
      return {label:'Laptop <1>',same_ip:!other,require_code_confirm:other}
    }
    const page=await context.approval('K7PM-4XTQ')
    assert.match(page,/Laptop &lt;1&gt;/)
    assert.match(page,/@ivy/)
    assert.equal(page.includes('id="approve-pair"'),other)
    assert.equal(page.includes('data-a="approve:K7PM-4XTQ"'),!other)
    // The visible page never gives the code away: the person has to read it off the device.
    assert.equal(page.replace(/<input type="hidden"[^>]*>/,'').includes('K7PM-4XTQ'),!other)
    if(other)await context.submit({id:'approve-pair'})
    else await click('approve:K7PM-4XTQ')
    assert.deepEqual(calls,[['/auth/device/pending?code=K7PM-4XTQ',undefined],
      ['/auth/device/approve',{code:'K7PM-4XTQ',confirm_code:other?'k7pm4xtq':undefined}]])
    state.user=undefined
    assert.match(await context.approval('K7PM-4XTQ'),/data-a="passkey"/)
    assert.equal(calls.length,2)
  }
})

test('approval counts down for 15 seconds and leaves instructions if closing is blocked',async()=>{
  for(const exit of ['close','stay','back','pagehide','pending']){
    const {context,state,location,click,page}=app({live:true})
    location.pathname='/pair/K7PM-4XTQ'
    state.repos=[]
    let now=0,timer,closed=0
    context.Date={now:()=>now}
    context.setTimeout=(fn,delay)=>timer={fn,delay}
    context.clearTimeout=id=>{if(id===timer)timer=undefined}
    context.window.close=()=>{closed++}
    context.request=async path=>path==='/me'?state:{}
    const approval=click('approve:K7PM-4XTQ')
    if(exit==='pending')await click('go:/')
    await approval
    if(exit==='pending'){
      assert.equal(timer,undefined)
      assert.doesNotMatch(page.innerHTML,/Dispositivo vinculado/)
      continue
    }
    assert.match(page.innerHTML,/<h2>Dispositivo vinculado<\/h2>/)
    assert.match(page.innerHTML,/data-a="go:\/".*Ir a Kai Web/)
    const status=context.document.querySelector('#pair-status')
    for(let left=15;left>0;left--){
      assert.equal(status.textContent,`Podés volver a Mirai. Esta pestaña se cerrará automáticamente en ${left} s.`)
      assert.equal(closed,0)
      assert.equal(timer.delay,1000)
      if(left===13&&exit!=='close'){
        if(exit==='stay')await click('go:/')
        else context.window[exit==='back'?'popstate':'pagehide']()
        break
      }
      now+=timer.delay
      const {fn}=timer
      timer=undefined
      fn()
    }
    assert.equal(timer,undefined)
    assert.equal(closed,exit==='close'?1:0)
    if(exit==='close'||exit==='pagehide'){
      assert.equal(status.textContent,'Podés cerrar esta pestaña y volver a Mirai.')
    }
    if(exit==='stay')assert.equal(location.pathname,'/')
  }
})

test('a wrong code is refused in place, and a network that changed asks for it',async()=>{
  const {context,click}=app()
  const refuse=async()=>{throw Object.assign(Error('code_confirmation_required'),{status:403})}
  context.request=refuse
  await assert.rejects(context.approve('K7PM-4XTQ','AAAA-BBBB'),/no coincide/)
  let rendered=0
  context.render=async()=>{rendered++}
  await click('approve:K7PM-4XTQ')
  assert.equal(rendered,1)
  for(const [status,text] of [[404,/no existe o venció.*id="enter-pair"/s],[409,/ya está vinculado/]]){
    context.request=async()=>{throw Object.assign(Error('no'),{status})}
    assert.match(await context.approval('K7PM-4XTQ'),text)
  }
})

test('source highlighting preserves strings, comments and escaped text',()=>{
  const {context}=app()
  const line='var name = "if <text>" // else'
  assert.equal(context.sourceLine('sol.gd',line),'<b>var</b> name = &quot;if &lt;text&gt;&quot; // else')
  assert.equal(context.sourceLine('README.md',line),'var name = &quot;if &lt;text&gt;&quot; // else')
})

test('login and registration preserve the device hint and allow other authenticators',async()=>{
  for(const [intent,method] of [['login','get'],['signup','create']]){
    const {context,state}=app()
    const calls=[]
    context.request=async path=>{
      calls.push(path)
      if(path.endsWith('/start'))return {publicKey:{challenge:'AQ',user:{id:'Ag'},hints:['client-device']}}
      return state
    }
    context.navigator.credentials[method]=async({publicKey})=>{
      assert.deepEqual([...publicKey.hints],['client-device'])
      assert.equal(publicKey.authenticatorSelection?.authenticatorAttachment,undefined)
      assert.equal(publicKey.challenge[0],1)
      if(method==='create')assert.equal(publicKey.user.id[0],2)
      return {rawId:new Uint8Array([1]),response:{}}
    }
    await context.passkey(intent)
    const path=method==='create'?'/auth/register':'/auth/login'
    assert.deepEqual(calls,[path+'/start',path+'/finish'])
  }
})

test('sensitive actions retry once after same-account passkey login',async()=>{
  for(const [action,path] of [['approve:CODE','device/approve'],['remove-key:devices/a','devices/a'],
                             ['rotate-code','recovery/rotate'],['add-key','register/start']]){
    const {context,state,click}=app()
    const calls=[]
    context.request=async url=>{
      calls.push(url)
      if(calls.length===1)throw Object.assign(Error('reauth_required'),{status:403})
      if(url==='/auth/login/start')return {publicKey:{challenge:'AQ'}}
      if(url==='/auth/login/finish')return state
      throw Error('retry reached')
    }
    await assert.rejects(click(action),/retry reached/)
    assert.deepEqual(calls,['/auth/'+path,'/auth/login/start','/auth/login/finish','/auth/'+path])
  }
  const {context,state,click}=app()
  state.user.passkeys=[]
  context.request=async()=>{throw Object.assign(Error('reauth_required'),{status:403})}
  await assert.rejects(click('rotate-code'),/kai login --web/)
})

test('security controls, one-time code acknowledgement and device review',async()=>{
  const {context,modal,state,devices,click}=app()
  context.account()
  assert.match(modal.innerHTML,/Generar código de recuperación/)
  assert.match(modal.innerHTML,/Cerrar otras sesiones/)
  context.request=async(path,method)=>{
    assert.equal(method,'POST')
    if(path==='/auth/sessions/revoke-others')return {revoked:1}
    assert.equal(path,'/auth/recovery/rotate')
    return {recovery_code:'test-code'}
  }
  await click('revoke-others')
  await click('rotate-code')
  assert.ok(modal.closeRemoved)
  assert.match(modal.innerHTML,/test-code.*Copiar.*Descargar.*Ya lo guardé/s)
  let prevented=false
  modal.cancel({preventDefault(){prevented=true}})
  assert.ok(prevented)
  state.has_recovery_code=true
  await click('saved:rotate')
  assert.doesNotMatch(modal.innerHTML,/test-code/)
  assert.match(modal.innerHTML,/Regenerar código/)
  context.showRecovery({recovery_code:'next-code'},'recover')
  assert.match(modal.innerHTML,/saved:recover/)
  await click('saved:recover')
  assert.ok(devices.focused&&devices.visible)
  assert.match(modal.innerHTML,/Revisá los dispositivos/)
})


test('cancelling reauthentication or choosing an unrelated credential stops the action',async()=>{
  for(const accept of [false,true]){
    const {context,click}=app({confirm:()=>accept})
    const calls=[]
    context.navigator.credentials.get=async()=>({rawId:new Uint8Array([2])})
    context.request=async path=>{
      calls.push(path)
      if(path==='/auth/login/start')return {publicKey:{challenge:'AQ'}}
      throw Object.assign(Error('reauth_required'),{status:403})
    }
    await assert.rejects(click('rotate-code'),accept?/Elegí una passkey de @ivy/:/cancelada/)
    assert.deepEqual(calls,accept?['/auth/recovery/rotate','/auth/login/start']:['/auth/recovery/rotate'])
  }
})

test('Google callback errors show fixed Spanish messages and discard stale signup state',async()=>{
  const {context,state,storage,location}=app({hash:'#google-error=cancelled'})
  state.authenticated=true
  storage.set('kai.google.pending','123')
  storage.set('kai.google.return','/pair/ABCD')
  const messages=[]
  context.toast=text=>messages.push(text)
  await context.boot()
  assert.match(messages[0],/Se canceló/)
  assert.equal(location.hash,'')
  assert.equal(location.pathname,'/')
  assert.equal(storage.size,0)
  location.pathname='/studio/game'
  location.search='?ref=main'
  for(const [code,match] of [['invalid_state',/venció/],['reauth_required',/iniciar sesión en Kai/],
    ['already_linked',/ya está vinculada/],['busy',/ocupado/],['failed',/No se pudo/]]){
    location.hash='#google-error='+code
    context.window.hashchange()
    assert.equal(location.hash,'')
    assert.equal(location.pathname+location.search,'/studio/game?ref=main')
    assert.match(messages.at(-1),match)
  }
  const fallback=messages.at(-1)
  for(const value of ['<img src=x>','constructor','__proto__']){
    location.hash='#google-error='+value
    context.window.hashchange()
    assert.equal(messages.at(-1),fallback)
    assert.equal(location.hash,'')
  }
  location.hash='#settings'
  context.window.hashchange()
  assert.equal(location.hash,'#settings')
  assert.equal(messages.length,9)
})

test('a disabled Google link cannot replace the last active passkey or device',()=>{
  const {context,state,modal}=app()
  state.google_linked=true
  state.user.devices=[{key:'a',name:'Old',revoked:true}]
  for(const method of ['passkeys','devices']){
    if(method==='devices'){
      state.user.passkeys=[]
      state.user.devices.push({key:'b',name:'Phone',revoked:false})
    }
    state.google_enabled=false
    context.account()
    assert.doesNotMatch(modal.innerHTML,/data-a="remove-key:/)
    assert.match(modal.innerHTML,/disabled[^>]*>Revocar/)
    state.google_enabled=true
    context.account()
    assert.ok(modal.innerHTML.includes('data-a="remove-key:'+method+'/'))
  }
})

test('Google visibility follows /me on welcome, login, pairing and Settings',async()=>{
  const {context,state,modal}=app()
  const user=state.user
  for(const enabled of [false,true]){
    state.google_enabled=enabled
    state.user=undefined
    context.login()
    for(const view of [context.welcome(),modal.innerHTML,await context.approval('K7PM-4XTQ')]){
      assert.equal(view.includes('Continuar con Google'),enabled)
    }
    state.user=user
    context.account()
    assert.equal(modal.innerHTML.includes('Vincular Google a @ivy'),enabled)
  }
})

test('Google sign-in returns to the pairing request once and ignores unsafe destinations',async()=>{
  const {context,state,location,storage,page,click}=app({live:true})
  state.google_enabled=true
  state.authenticated=true
  location.pathname='/pair/K7PM-4XTQ'
  context.request=async(path,method,data)=>{
    if(path==='/me')return state
    if(path==='/auth/google/start'){
      assert.equal(data.intent,'login')
      return {url:'https://accounts.google.com/test'}
    }
    assert.equal(path,'/auth/device/pending?code=K7PM-4XTQ')
    return {label:'Desk'}
  }
  await click('google')
  assert.equal(location.redirect,'https://accounts.google.com/test')
  assert.equal(storage.get('kai.google.return'),location.pathname)
  location.pathname='/'
  await context.boot()
  assert.equal(location.pathname,'/pair/K7PM-4XTQ')
  assert.match(page.innerHTML,/Vincular Desk/)
  assert.equal(storage.size,0)
  for(const unsafe of ['//elsewhere','/\\elsewhere','https://elsewhere','/#token=x','/api/v1/auth/google/callback']){
    storage.set('kai.google.return',unsafe)
    assert.equal(context.returnPath(),'/')
  }
})

test('Google signup gathers the handle, preserves the invite and suggests a passkey without a recovery screen',async()=>{
  const {context,state,storage,location,page,modal}=app({live:true})
  location.pathname='/signup/google'
  storage.set('kai.google.return','/invite/AAAA-BBBB-CCCC')
  state.google_enabled=true
  state.repos=[]
  state.user=undefined
  let message
  context.toast=text=>message=text
  context.request=async(path,method,data)=>{
    if(path==='/me')return state
    assert.equal(path,'/auth/google/finish')
    assert.equal(method,'POST')
    assert.deepEqual({...data},{mode:'create',handle:'sol',name:'Sol',invite:'AAAA-BBBB-CCCC'})
    state.user={handle:'sol'}
    state.authenticated=true
    return state
  }
  await context.boot()
  assert.match(page.innerHTML,/google-create.*name="handle".*AAAA-BBBB-CCCC.*Ya tengo cuenta Kai.*passkey.*Token de CLI/s)
  context.FormData=class{*[Symbol.iterator](){yield ['handle','sol'];yield ['name','Sol'];yield ['invite','AAAA-BBBB-CCCC']}}
  await context.submit({id:'google-create'})
  assert.match(message,/agregar una passkey/)
  assert.ok(!modal.open)
  assert.equal(location.pathname,'/')
  assert.equal(storage.size,0)
})

test('existing accounts explicitly confirm Google linking after a passkey or CLI token',async()=>{
  for(const token of [false,true]){
    const {context,state,storage,location,page,click}=app({live:true,hash:token?'#token=abc':''})
    const user=state.user
    state.google_enabled=true
    state.user=undefined
    state.repos=[]
    storage.set('kai.google.pending',String(Date.now()+600000))
    storage.set('kai.google.return','/pair/K7PM-4XTQ')
    if(!token)location.pathname='/signup/google'
    let linked=false
    context.navigator.credentials.get=async()=>({rawId:new Uint8Array([1]),response:{}})
    context.request=async(path,method,data)=>{
      switch(path){
        case '/me':return state
        case '/auth/redeem/preview':return user
        case '/auth/login/start':return {publicKey:{challenge:'AQ'}}
        case '/auth/redeem':case '/auth/login/finish':
          state.user=user
          state.authenticated=true
          return state
        case '/auth/google/finish':
          assert.deepEqual({...data},{mode:'link'})
          linked=true
          return {ok:true}
        case '/auth/device/pending?code=K7PM-4XTQ':return {label:'Laptop'}
        default:throw Error(path)
      }
    }
    await context.boot()
    await click(token?'redeem-token':'passkey')
    assert.match(page.innerHTML,/Vincular Google a @ivy/)
    assert.ok(!linked)
    await click('google-finish')
    assert.ok(linked)
    assert.equal(location.pathname,'/pair/K7PM-4XTQ')
    assert.equal(storage.size,0)
  }
})

test('Settings starts a Google link, protects the last credential and unlinks with another credential',async()=>{
  const {context,state,modal,location,click}=app({hash:'#settings'})
  state.google_enabled=true
  const calls=[]
  context.request=async(path,method,data)=>{
    calls.push([path,method,data?.intent])
    return {url:'https://accounts.google.com/test'}
  }
  await context.boot()
  assert.match(modal.innerHTML,/Vincular Google a @ivy/)
  await click('google-link')
  assert.equal(location.redirect,'https://accounts.google.com/test')
  state.google_linked=true
  state.user.passkeys=[]
  state.user.devices=[{key:'123',revoked:true}]
  context.account()
  assert.match(modal.innerHTML,/único acceso.*disabled>Desvincular Google/s)
  state.user.devices[0].revoked=false
  context.account()
  assert.match(modal.innerHTML,/data-a="google-unlink"/)
  await click('google-unlink')
  assert.deepEqual(calls,[['/auth/google/start','POST','link'],['/auth/google','DELETE',undefined]])
})
