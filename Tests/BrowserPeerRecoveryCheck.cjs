'use strict';
// Chromium compositor with synthetic video tracks and mocked LAN signaling.
const {chromium}=require(process.env.TOUPING_PLAYWRIGHT_MODULE || 'playwright-core');
const assert=require('node:assert/strict'), path=require('node:path');

(async()=>{
  const browser=await chromium.launch({
    executablePath:process.env.TOUPING_BROWSER_EXECUTABLE,
    args:['--autoplay-policy=no-user-gesture-required']
  });
  try {
    async function receiver() {
      const page=await browser.newPage();
      let joins=0;
      await page.addInitScript(()=>{
        window.fixturePeers=[];
        window.RTCPeerConnection=class {
          constructor() {
            this.connectionState='new';
            this.iceConnectionState='checking';
            fixturePeers.push(this);
          }
          createDataChannel(){return {};}
          async getStats(){return new Map();}
          close(){this.connectionState='closed';}
        };
        window.setFixtureState=(index,state)=>{
          const peer=fixturePeers[index];
          peer.connectionState=peer.iceConnectionState=state;
          peer.onconnectionstatechange();
        };
        const canvas=document.createElement('canvas'), context=canvas.getContext('2d');
        setInterval(()=>{
          context.fillStyle='red';
          context.fillRect(0,0,canvas.width,canvas.height);
        },60);
        window.startFixtureVideo=index=>{
          setFixtureState(index,'connected');
          fixturePeers[index].ontrack({track:canvas.captureStream(15).getVideoTracks()[0]});
        };
        window.startFixtureCamera=index=>{
          const track=canvas.captureStream(15).getVideoTracks()[0];
          Object.defineProperty(track,'id',{value:'touping-camera-v1'});
          fixturePeers[index].ontrack({track});
          return track.id;
        };
      });
      await page.route('http://127.0.0.1:20641/**',route=>{
        const name=new URL(route.request().url()).pathname.slice(1)||'receiver.html';
        if(name==='receiver-room.js') return route.fulfill({body:'',contentType:'application/javascript'});
        if(['receiver.html','receiver.js','receiver-i18n.js','receiver-auth.js'].includes(name)) {
          return route.fulfill({path:path.resolve('Server/Web',name),contentType:name.endsWith('.js')?'application/javascript':'text/html'});
        }
        if(name==='challenge') return route.fulfill({json:{id:'fixture',nonce:'0123456789abcdef0123456789abcdef'}});
        if(name==='join') return route.fulfill({json:{id:'fixture-'+(++joins)}});
        return route.fulfill({json:{events:[]}});
      });
      await page.goto('http://127.0.0.1:20641/#code=61328407');
      await page.fill('#password','Fixture-only-71');
      await page.fill('#application','Peer recovery fixture');
      await page.click('#start');
      await page.waitForFunction(()=>fixturePeers.length===1);
      await page.evaluate(()=>startFixtureVideo(0));
      await page.waitForFunction(()=>document.getElementById('diagnostics').textContent.includes('已收到画面'));
      return {page, joins:()=>joins};
    }

    const affected=await receiver();
    const healthy=await receiver();
    const cameraID=await affected.page.evaluate(()=>startFixtureCamera(0));
    await affected.page.waitForFunction(()=>!document.getElementById('camera-window').hidden);
    const tracks=await affected.page.evaluate(()=>[
      document.querySelector('#video').srcObject.getVideoTracks()[0].id,
      document.querySelector('#remote-camera').srcObject.getVideoTracks()[0].id
    ]);
    assert.notEqual(tracks[0],cameraID);
    assert.equal(tracks[1],cameraID);
    await affected.page.locator('#camera-handle').press('ArrowLeft');
    assert.match(await affected.page.locator('#camera-window').evaluate(node=>node.style.left),/px$/);
    await affected.page.locator('#camera-collapse').click();
    assert.equal(await affected.page.locator('#camera-window').evaluate(node=>node.hidden),true);
    await affected.page.locator('#camera-show').click();
    assert.equal(await affected.page.locator('#camera-window').evaluate(node=>node.hidden),false);

    await affected.page.evaluate(()=>{
      setFixtureState(0,'disconnected');
      setFixtureState(0,'connected');
      setFixtureState(0,'failed');
      setFixtureState(0,'disconnected'); // Repeated failures must share the same pending retry.
    });
    await affected.page.waitForFunction(()=>fixturePeers.length===2,null,{timeout:14000});
    await affected.page.waitForFunction(()=>document.getElementById('status').textContent.includes('等待投送者接受'));
    assert.equal(affected.joins(),2);
    assert.equal(healthy.joins(),1);
    assert.equal(await healthy.page.evaluate(()=>fixturePeers[0].connectionState),'connected');
    assert.equal(await healthy.page.locator('#video').evaluate(video=>video.paused),false);

    await affected.page.evaluate(()=>startFixtureVideo(1));
    await affected.page.waitForFunction(()=>document.getElementById('diagnostics').textContent.includes('已收到画面'));
    await affected.page.evaluate(()=>setFixtureState(1,'failed'));
    await affected.page.waitForFunction(()=>document.getElementById('start').disabled===false,null,{timeout:14000});
    assert.equal(affected.joins(),2);
    console.log('PASS one bounded peer-specific rejoin, approval preserved, healthy receiver uninterrupted, camera track isolated and movable');
  } finally {await browser.close();}
})().catch(error=>{console.error(error);process.exitCode=1;});
