// Run with node --test kai/hub/web_app_test.mjs. Exercise the embedded script
// with in-memory UI and WebAuthn adapters. No network or browser is needed.
import assert from 'node:assert/strict'
import {readFileSync} from 'node:fs'
import {test} from 'node:test'
import vm from 'node:vm'

const html=readFileSync(new URL('web_app.html',import.meta.url),'utf8')
const script=html.split('<script>')[1].split('</script>')[0].replace(/\nboot\(\)\s*$/,'')
function app({hash='',confirm=()=>true}={}){
  const user={id:'1',handle:'ivy',devices:[],passkeys:[{id:'AQ',name:'Phone',added_at:0}]}
  const state={user,sessions_count:2,has_recovery_code:false}
  const modal={
    addEventListener(name,fn){this[name]=fn},
    querySelector(selector){return selector.includes('cancel')?{remove(){modal.closeRemoved=true}}:null},
    showModal(){this.open=true},close(){this.open=false},replaceChildren(){this.innerHTML=''}
  }
  const devices={focus(){this.focused=true},scrollIntoView(){this.visible=true}}
  const location={hash,pathname:'/',search:''}
  const context=vm.createContext({
    location,history:{replaceState(){location.hash=''}},confirm,state,atob,btoa,
    localStorage:{getItem(){}},window:{addEventListener(){},PublicKeyCredential:{}},
    navigator:{userAgent:'test',credentials:{
      async get({publicKey}){
        assert.equal(publicKey.allowCredentials[0].id[0],1)
        return {rawId:new Uint8Array([1]),response:{}}
      }
    }},
    document:{body:{classList:{toggle(){}}},addEventListener(){},querySelector(selector){
      if(selector==='#dialog')return modal
      if(selector==='#devices')return devices
      if(selector==='#recovery')return modal.innerHTML?.includes('id="recovery"')
      return null
    }}
  })
  vm.runInContext(script+'\nme=state;render=async()=>{};toast=()=>{};go=()=>{}',context)
  return {context,modal,state,devices,location,click:a=>context.action({dataset:{a}})}
}

test('fragment is cleared before confirmation and cancellation preserves the session',async()=>{
  for(const accept of [true,false]){
    let asked=false
    const {context,state,location}=app({hash:'#token=test',confirm:()=>{asked=true;return accept}})
    const calls=[]
    context.request=async(path,method,body)=>{
      assert.equal(location.hash,'')
      calls.push([path,body?.token])
      return state
    }
    await context.boot()
    assert.ok(asked)
    assert.deepEqual(calls,accept?[['/me',undefined],['/auth/redeem','test']]:[['/me',undefined]])
  }
})

test('empty directory, login and signup distinguish local passkeys and Kai pairing',()=>{
  const {context,modal,state}=app()
  state.repos=[]
  state.authenticated=false
  const guest=context.home()
  assert.match(guest,/data-a="passkey"/)
  assert.match(guest,/data-a="web-pair"/)
  assert.match(guest,/data-a="signup"/)
  assert.doesNotMatch(guest,/id="search"/)
  for(const open of [()=>context.login(),()=>context.registerForm(false)]){
    open()
    assert.match(modal.innerHTML,/Usar huella .*Touch ID, Windows Hello .*data-a="web-pair".*sin Bluetooth/s)
  }
  assert.match(modal.innerHTML,/¿Ya tenés cuenta\?/)
  state.authenticated=true
  assert.match(context.home(),/data-a="new-repo".*kai push.*kai clone/s)
  assert.doesNotMatch(context.home(),/data-a="web-pair"/)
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
