'use strict';
(() => {
  const $ = id => document.getElementById(id);
  const catalog=window.ToupingI18n;
  const language=(navigator.languages || [navigator.language]).map(x=>x.toLowerCase()).find(x=>x.startsWith('zh') || catalog.languages.includes(x.split('-')[0])) || 'en';
  const lang=/^zh-(tw|hk|mo|hant)/.test(language)?'zh-Hant':language.split('-')[0];
  const locale=catalog.languages.indexOf(lang);
  const t=text=>catalog.strings[text]?.[locale] || text;
  document.documentElement.lang=locale<0?'zh-Hans':catalog.languages[locale];
  document.querySelectorAll('[data-i18n]').forEach(el=>{el.textContent=t(el.dataset.i18n);});
  const controlText=(node,text)=>{(node.querySelector?.('.control-label')||node).textContent=t(text);};
  document.title='李知本·投屏自由 · '+t('接收工作台');
  const local = location.protocol === 'http:';
  const initial = (new URLSearchParams(location.hash.slice(1)).get('invite') || new URLSearchParams(location.hash.slice(1)).get('code'));
  // Per-origin, bounded local profiles. Never cookies or URL query parameters.
  const readPreference=(key,fallback)=>{try{return localStorage.getItem(key)??fallback;}catch(_){return fallback;}};
  const writePreference=(key,value)=>{try{localStorage.setItem(key,value);}catch(_){}};
  let profiles={},profileOrder=[];
  try {
    const saved=JSON.parse(readPreference('touping-receiver-profiles','{}'));
    if(saved && typeof saved==='object') {
      const entries=Array.isArray(saved)?saved.filter(x=>x && typeof x==='object').map(x=>[x.code,x]):Object.entries(saved);
      for(const [code,value] of entries.slice(-32))if(/^\d{6,36}$/.test(code) && value && typeof value==='object'){
        profiles[code]={password:typeof value.password==='string'?value.password.slice(0,256):'',application:typeof value.application==='string'?value.application.slice(0,200):''};
        profileOrder=profileOrder.filter(x=>x!==code);profileOrder.push(code);
      }
    }
  } catch(_) {}
  let profileCode='';
  const rememberProfile=()=>{
    if(!profileCode)return;
    delete profiles[profileCode];profileOrder=profileOrder.filter(code=>code!==profileCode);
    const password=$('password').value.slice(0,256),application=$('application').value.slice(0,200);
    if(password||application){profiles[profileCode]={password,application};profileOrder.push(profileCode);}
    while(profileOrder.length>32)delete profiles[profileOrder.shift()];
    writePreference('touping-receiver-profiles',JSON.stringify(profileOrder.map(code=>({code,...profiles[code]}))));
  };
  const restoreProfile=()=>{
    rememberProfile();
    const code=ToupingAuth.code($('code').value);profileCode=/^\d{6,36}$/.test(code)?code:'';
    $('password').value=profiles[profileCode]?.password||'';$('application').value=profiles[profileCode]?.application||'';
    if(profileCode)writePreference('touping-receiver-last-code',profileCode);
  };
  $('code').value=/^\d{6,36}$/.test(initial||'')?initial:readPreference('touping-receiver-last-code','');
  restoreProfile();
  $('code').addEventListener('input',restoreProfile);
  for(const id of ['password','application'])$(id).addEventListener('input',rememberProfile);
  // Codes stay in the fragment, never in HTTP requests, referrers or page titles.
  $('route').textContent = local ? '局域网接收 · 输入连接密码和申请文字，由投送者批准后接入。' : '公网邀请 · 输入连接密码和申请文字，由投送者批准后接入；画面不经过服务器。';
  $('notice').textContent += local ? ' 仅在可信局域网使用此 HTTP 地址。' : ' 公网连接记录来源 IP、浏览器类型及随机应用标识；SVIP投屏者可在直连失败后为该对象使用境内服务器中转。';
  let current = null;
  function status(text) { $('status').textContent = t(text); }
  function tally(target, candidate) {
    if(target.seen.has(candidate) || target.seen.size >= 64) return;
    target.seen.add(candidate);
    const type=/ typ (host|srflx|prflx|relay)/.exec(candidate)?.[1];
    if(type) target[type]=(target[type] || 0)+1;
    const address=candidate.split(/\s+/)[4] || '';
    if(address.endsWith('.local')) target.mdns++; else if(address.includes(':')) target.v6++; else if(/^\d+\./.test(address)) target.v4++;
  }
  function connectionPath(stats, s) {
    let transport;
    stats.forEach(item=>{if(item.type==='transport' && item.selectedCandidatePairId)transport=item;});
    const pair=transport && stats.get(transport.selectedCandidatePairId);
    if(!pair)return '当前媒体路径：等待实际路径统计';
    const local=stats.get(pair.localCandidateId)||{},remote=stats.get(pair.remoteCandidateId)||{};
    const address=c=>c.address||c.ip||'';
    const nonPublic=value=>{
      const text=String(value).toLowerCase().split('%')[0];
      if(text.endsWith('.local')||!text)return null;
      if(text.startsWith('::ffff:'))return nonPublic(text.slice(7));
      if(text.includes(':'))return /^(fc|fd|fe[89ab])/.test(text)||text==='::1'||text==='::'||text.startsWith('ff');
      const parts=text.split('.').map(Number);
      if(parts.length!==4||parts.some(x=>!Number.isInteger(x)||x<0||x>255))return null;
      const [a,b]=parts;return [0,10,127].includes(a)||(a===172&&b>=16&&b<=31)||(a===192&&b===168)||(a===169&&b===254)||(a===100&&b>=64&&b<=127)||a>=224;
    };
    let route='直连（地址隐藏，USB/局域网未确认）';
    if(local.candidateType==='relay'||remote.candidateType==='relay')route='服务器中转';
    else if(/^127\./.test(address(remote))||address(remote)==='::1')route='本机回环直连';
    else if(local.networkType==='vpn')route='VPN/隧道直连（底层网络未知）';
    else if(nonPublic(address(local))===true&&nonPublic(address(remote))===true)route='内网地址直连（USB/局域网介质未确认）';
    else if(nonPublic(address(remote))===false)route='公网地址直连（可能同网回环）';
    else if([local.candidateType,remote.candidateType].some(x=>['srflx','prflx'].includes(x)))route='公网候选直连（范围待确认）';
    const network={wifi:'Wi-Fi',ethernet:'有线网络（USB未确认）',cellular:'蜂窝网络',vpn:'VPN/隧道'}[local.networkType]||'浏览器未公开（不能确认USB/Wi-Fi）';
    const protocol=String(local.protocol||remote.protocol||'未知').toUpperCase();
    if (s) s.safePath = {
      route, network, protocol: ['UDP','TCP'].includes(protocol)?protocol:'未知',
      candidates: [local,remote].map(c=>['host','srflx','prflx','relay'].includes(c.candidateType)?c.candidateType:'未知').join(' → '),
      linkLocal: [local,remote].some(c=>/^169\.254\.|^fe[89ab]/i.test(address(c))),
      rtt: Number.isFinite(pair.currentRoundTripTime)?Math.round(pair.currentRoundTripTime*1000):null
    };
    const endpoint=c=>`${address(c)||'地址隐藏'}:${c.port??'—'}`;
    return `当前媒体路径：${route}\n本机接口：${network}\n传输协议：${protocol}\n实际媒体：${endpoint(local)} → ${endpoint(remote)}\n候选类型：${local.candidateType||'未知'} → ${remote.candidateType||'未知'}`;
  }
  let lastReport = '';
  document.addEventListener('visibilitychange', () => {
    if (!current || current.closed) return;
    current.previousVideoSample = null;
    current.stalledSamples = 0;
    current.videoDiagnosis = '';
    if (document.visibilityState === 'visible') resumeWatching();
    diagnostics(current);
  });
  function diagnostics(s) {
    const phase = s.closed?'已结束':s.picture?'已收到画面':s.connected?'媒体已连接':s.awaitingApproval?'等待审批':s.paired?'正在检查直连':'等待配对';
    const ice = s.pc.iceConnectionState;
    const entry = phase + ' / ' + (s.signalStage || '等待信令') + ' / ICE ' + ice + ' / ' + document.visibilityState;
    s.reportStart ??= performance.now();
    s.reportHistory ??= [];
    if (s.reportHistory.at(-1)?.entry !== entry) {
      s.reportHistory.push({entry, seconds: Math.floor((performance.now()-s.reportStart)/1000)});
      if (s.reportHistory.length > 24) s.reportHistory.shift();
    }
    const lines = ['投屏网页连接诊断 • 121', local?'入口 局域网页':'入口 公网页面',
      '阶段 ' + phase, 'ICE ' + ice + ' / 收集 ' + s.pc.iceGatheringState,
      '信令阶段 ' + (s.signalStage || '等待信令'),
      'WebSocket 关闭码 ' + (s.wsCloseCode ?? '未收到'),
      '候选（本机/对端） ' + [s.localCandidates,s.remoteCandidates].map(c=>`IPv4=${c.v4||0}, IPv6=${c.v6||0}, mDNS=${c.mdns||0}`).join(' / '),
      'STUN 错误次数 ' + s.stunErrors + ' / 最近错误码 ' + (s.stunCode || '无'),
      '最近阶段 ' + s.reportHistory.map(x=>`+${x.seconds}s ${x.entry}`).join(' → ')];
    lines.push('观看判断 ' + viewingDiagnosis(s));
    if (s.closed) lines.push('结束原因 ' + (s.safeEnd || '已断开'));
    if (s.safePath) {
      const p = s.safePath;
      lines.push(`最近路径 ${p.route} / ${p.network} / ${p.protocol} / ${p.candidates}`,
        `链路本地地址 ${p.linkLocal?'有':'未检测到'} / RTT ${p.rtt??'—'} ms`);
    }
    for (const key of ['packetsReceived','packetsLost','bytesReceived','framesDecoded','framesDropped','freezeCount','jitter']) {
      const value = s.media?.[key];
      if (Number.isFinite(value)) lines.push(key + ' ' + value);
    }
    lastReport = lines.join('\n');

    const describe=c=>`host=${c.host||0}, srflx=${c.srflx||0}, IPv4=${c.v4}, IPv6=${c.v6}, mDNS=${c.mdns}`;
    $('diagnostics').textContent=`网页版本：121\n阶段：${s.closed?'已结束':s.connected?(s.picture?'已收到画面':'已直连，等待画面'):s.paired?'配对完成，直连检查':'等待配对'}\n${s.path||'当前媒体路径：等待实际路径统计'}\n先尝试设备直连；失败后仅SVIP投屏者可为该对象启用服务器中转\n观看判断：${viewingDiagnosis(s)}\n最近采样传输：${s.flowing||'等待采样'}\nICE：${s.pc.iceConnectionState} / 收集：${s.pc.iceGatheringState}\n本机候选：${describe(s.localCandidates)}\n对端候选：${describe(s.remoteCandidates)}\nSTUN错误次数：${s.stunErrors}，最近错误码：${s.stunCode||'无'}\n${mediaDescription(s)}`;
  }
  $('copy-diagnostics')?.addEventListener('click', async () => {
    const button = $('copy-diagnostics');
    const text = lastReport || '投屏网页连接诊断 • 121\n尚未开始连接';
    try {
      if (!navigator.clipboard) throw Error();
      await navigator.clipboard.writeText(text);
      button.textContent = '已复制连接诊断';
    } catch {
      const field = $('copy-diagnostics-text');
      field.hidden = false;
      field.value = text;
      field.select();
      try {
        if (document.execCommand('copy')) {
          button.textContent = '已复制连接诊断';
          field.hidden = true;
        }
      } catch {}
    }
  });
  function viewingDiagnosis(s) {
    const video = $('video');
    if (s.closed) return '已断开';
    if (['failed','disconnected','closed'].includes(s.pc.connectionState)) return '媒体连接已中断';
    if (!s.connected) return '等待媒体连接';
    if (document.visibilityState === 'hidden') return '页面在后台';
    if (video.error) return '播放器发生媒体错误';
    if (video.paused && s.playError === 'NotAllowedError') return '浏览器需要点击继续播放';
    if (s.stream?.getVideoTracks()[0]?.readyState === 'ended') return '视频轨道已结束';
    if (!s.stream?.getVideoTracks().length) return '等待视频轨道';
    if (video.paused) return '播放器已暂停';
    return s.videoDiagnosis || '暂无法判断画面状态';
  }
  function assessVideo(s, inbound, presented) {
    const previous = s.previousVideoSample;
    const now = performance.now();
    s.previousVideoSample = {inbound, presented, now};
    const delta = (key) => {
      const before = previous?.inbound?.[key], after = inbound?.[key];
      return Number.isFinite(before) && Number.isFinite(after) && after >= before ? after-before : null;
    };
    if (!previous || !inbound || previous.inbound?.id !== inbound.id || now-previous.now > 6000 ||
        document.visibilityState === 'hidden' || $('video').paused) {
      s.stalledSamples = 0;
      s.videoDiagnosis = '';
      return;
    }
    const bytes = delta('bytesReceived'), decoded = delta('framesDecoded');
    const displayed = Number.isFinite(presented) && Number.isFinite(previous.presented) &&
      presented >= previous.presented ? presented-previous.presented : null;
    const received = delta('packetsReceived'), lost = delta('packetsLost');
    const stalled = bytes > 0 && (decoded === 0 || (decoded > 0 && displayed === 0));
    s.stalledSamples = stalled ? (s.stalledSamples || 0)+1 : 0;
    if (s.stalledSamples >= 2) {
      s.videoDiagnosis = decoded === 0 ? '正在收包，视频解码暂未推进' : '视频正在解码，画面暂未更新';
    } else if (lost >= 3 && received !== null && lost/(received+lost) >= 0.05) {
      s.videoDiagnosis = '网络波动：近期视频包有丢失';
    } else if (displayed > 0) {
      s.videoDiagnosis = '画面正在更新';
    } else if (bytes === 0) {
      s.videoDiagnosis = '近期无新增视频数据，可能是静止画面';
    } else {
      s.videoDiagnosis = '';
    }
  }
  function mediaDescription(s) {
    const video=$('video'), track=s.stream?.getVideoTracks()[0], media=s.media;
    const value=key=>Number.isFinite(media?.[key])?media[key]:'未知';
    return `视频轨道：${track?`${track.readyState} / ${track.muted?'等待数据':'有数据'}`:'未收到'}\n视频RTP：包=${value('packetsReceived')} / 字节=${value('bytesReceived')}\n视频帧：收到=${value('framesReceived')} / 解码=${value('framesDecoded')} / 关键帧=${value('keyFramesDecoded')} / 丢弃=${value('framesDropped')}\n编码：${s.codec||'未知'}\n播放器：${video.videoWidth||0}×${video.videoHeight||0} / ready=${video.readyState} / ${video.paused?'暂停':'播放中'} / 已呈现=${s.presented??'未知'}\n播放错误：${s.playError||'无'} / 媒体错误码：${video.error?.code||'无'}\n统计：${s.statsError?'暂不可用':media?'已读取':'等待读取'}`;
  }
  function pictureReady(s) {
    const video=$('video');
    return video.videoWidth>0 && video.videoHeight>0 && video.readyState>=2 && (s.presented>0 || video.currentTime>0);
  }
  function mediaStatus(s) {
    if(current!==s || s.closed) return;
    updateResumeButton(s);
    if(!s.connected) {diagnostics(s);return;}
    const video=$('video');
    if(pictureReady(s)) {
      if(!s.picture) {s.picture=true;status('已连接 · 已收到画面');void maximize(true, s);}
    } else if(!s.picture && performance.now()-s.connectedAt>=12000) {
      if(s.playError) status('已直连，但播放器尚未播放；请点击“播放画面”');
      else if(!s.stream?.getVideoTracks().length) status('已直连，但没有收到视频轨道；请检查投送端是否仍在分享');
      else if(s.media && s.media.bytesReceived===0) status('已直连，但没有收到视频数据；请检查投送端是否仍在分享');
      else if(s.media && s.media.framesDecoded===0) status('已直连，视频尚未解码；请复制下方连接诊断');
      else if(video.paused) status('已直连，但播放器尚未播放；请点击“播放画面”');
      else status('已直连，仍未显示画面；请复制下方连接诊断');
    }
    diagnostics(s);
  }
  function playVideo(s, manual=false) {
    if (current !== s || s.closed) return;
    const video = $('video');
    if (!video.srcObject || (!manual && (!video.paused || s.playPending))) return;
    const attempt = {};
    s.playPending = attempt;
    const settle = error => {
      if (current !== s || s.closed || s.playPending !== attempt) return;
      s.playPending = null;
      s.playError = error ? (['NotAllowedError','NotSupportedError','AbortError'].includes(error.name) ? error.name : '播放失败') : '';
      mediaStatus(s);
    };
    try { Promise.resolve(video.play()).then(() => settle(), settle); }
    catch (error) { settle(error); }
  }
  function updateResumeButton(s) {
    const button = $('resume-video');
    const video = $('video');
    button.hidden = !s || s.closed || !s.stream?.getVideoTracks().length || !video.paused ||
      ['failed','disconnected','closed'].includes(s.pc.connectionState);
  }
  function resumeWatching() {
    const s = current;
    if (!s || s.closed || !s.picture || document.visibilityState !== 'visible') return;
    if (['failed','disconnected','closed'].includes(s.pc.connectionState)) return;
    const now = performance.now();
    if ($('video').paused && !s.playPending && now-(s.lastResumeAttempt ?? -Infinity) >= 2000) {
      s.lastResumeAttempt = now;
      playVideo(s);
    }
    mediaStatus(s);
  }
  async function sampleMedia(s) {
    if(current!==s || s.closed || !s.connected || s.statsBusy) return;
    s.statsBusy=true;
    try {
      const stats=await s.pc.getStats();
      if(current!==s || s.closed)return;
      let inbound;
      stats.forEach(item=>{if(item.type==='inbound-rtp' && (item.kind||item.mediaType)==='video' && !item.isRemote && item.trackIdentifier!=='touping-camera-v1' && (!s.screenMid || !item.mid || item.mid===s.screenMid))inbound ??= item;});
      s.path=connectionPath(stats, s);
      const counters=new Map(),flowing=[];
      stats.forEach(item=>{
        if(!['inbound-rtp','outbound-rtp'].includes(item.type)||!['video','audio'].includes(item.kind||item.mediaType))return;
        const outbound=item.type==='outbound-rtp',count=item[outbound?'bytesSent':'bytesReceived']||0;
        counters.set(item.id,count);
        if(count<=(s.mediaCounters?.get(item.id)||0))return;
        const codec=stats.get(item.codecId)?.mimeType||item.kind||item.mediaType;
        const label=(outbound?'发送':'接收')+((item.kind||item.mediaType)==='video'?'画面':'声音')+`（${codec}）`;
        if(!flowing.includes(label))flowing.push(label);
      });
      stats.forEach(item=>{
        if(item.type!=='data-channel'||!['touping-room-text-v1','native-video-stats-v1'].includes(item.label))return;
        for(const [key,direction] of [['bytesSent','发送'],['bytesReceived','接收']]) {
          const id=item.id+key,count=item[key]||0;counters.set(id,count);
          const label=direction+(item.label==='touping-room-text-v1'?'文字/控制':'诊断数据');
          if(count>(s.mediaCounters?.get(id)||0)&&!flowing.includes(label))flowing.push(label);
        }
      });
      s.mediaCounters=counters;s.flowing=flowing.length?flowing.sort().join('、'):'本次采样无新增可统计数据';
      s.media=inbound;s.statsError=false;
      const codec=inbound && stats.get(inbound.codecId);
      s.codec=codec && /^video\/(H264|VP8|VP9|AV1)$/i.test(codec.mimeType)?codec.mimeType:'';
      const quality=$('video').getVideoPlaybackQuality?.();
      const presented=Number.isFinite(quality?.totalVideoFrames) && Number.isFinite(quality?.droppedVideoFrames)
        ? quality.totalVideoFrames-quality.droppedVideoFrames : null;
      s.presented=presented;
      assessVideo(s,inbound,presented);
      mediaStatus(s);
    } catch(_) {if(current===s && !s.closed){s.statsError=true;s.videoDiagnosis='';s.previousVideoSample=null;s.stalledSamples=0;mediaStatus(s);}}
    finally {s.statsBusy=false;}
  }
  function requestRelay(s) {
    if(s.connected || s.relayEnabled || s.relayFailed) { if(s.relayEnabled)fail(s,Error('服务器中转连接失败')); return; }
    s.relayFailed=true; s.deadline=Date.now()+45000; clearTimeout(s.timeout);
    send(s,{type:'relay_failed'}); status('直连失败，等待投屏者SVIP中转授权…');
    s.timeout=setTimeout(()=>fail(s,Error('直连失败，中转未获授权或不可用')),45000);
  }
  function send(s, object) {
    if (current !== s || s.closed) return;
    if (++s.messages > 96 || (s.bytes += JSON.stringify(object).length) > 65536) throw Error('连接信息超过限制');
    if (local) {
      s.chain = s.chain.then(() => request('signal', {id:s.id, packet:object}, s)).catch(error => fail(s,error));
    } else if (s.ws && s.ws.readyState === WebSocket.OPEN) s.ws.send(JSON.stringify(object));
    else { if(s.pending.length >= 64) throw Error('等待信息过多'); s.pending.push(object); }
  }
  async function request(path, body, s) {
    const response = await fetch('./' + path, {method:'POST', headers:{'Content-Type':'application/json'},
      body:JSON.stringify(body), cache:'no-store', credentials:'omit', signal:s.abort.signal});
    const result = await response.json();
    if (!response.ok) throw Error(result.error || '连接请求失败');
    return result;
  }
  function stop(s, text) {
    if (!s || s.closed) return;
    if(s.connected) report(s, 'ended');
    window.ToupingRoom?.stop(s);
    if (current === s) {stopCameraPreview();clearRemoteCamera();}
    s.safeEnd = s.safeEnd || (/超时/.test(text || '')?'超时':/中断/.test(text || '')?'网络中断':/拒绝|密码|认证/.test(text || '')?'接入失败':text?'会话结束':'已断开');
    s.closed = true; clearTimeout(s.timeout); clearTimeout(s.disconnected); clearTimeout(s.retry); clearInterval(s.clock); clearInterval(s.mediaClock);
    if (local && s.id) fetch('./leave', {method:'POST', headers:{'Content-Type':'application/json'}, body:JSON.stringify({id:s.id}),keepalive:true}).catch(()=>{});
    s.abort.abort(); if(s.ws) s.ws.close(); diagnostics(s); s.pc.close();
    if (current === s) { setPageFullscreen(false); current = null; syncCameraControls(); updateResumeButton(null); $('video').srcObject = null; $('start').disabled=false; $('stop').disabled=true; $('play').disabled=true; status(text || '已断开'); }
  }
  function fail(s, error) { if (current === s && !s.closed) { console.warn('接收连接失败：', error.message); stop(s, error.message || '连接失败，请重试'); } }
  function cameraOffer(sdp) {
    const video = sdp.split(/\r?\nm=/).filter(section => section.startsWith('video ') && !/^video 0 /.test(section));
    const section = video.find(section => /^a=x-touping-camera:1\r?$/m.test(section) ||
      /^a=(?:msid:|ssrc:[^ ]+ msid:)[^\r\n]*\btouping-camera-v1\b/m.test(section)) ||
      (video.length === 2 ? video[1] : null);
    if (!section) return null;
    const mid = /^a=mid:(\S+)/m.exec(section)?.[1];
    return mid == null ? null : {mid, returnVideo:/^a=sendrecv\r?$/m.test(section)};
  }
  async function receive(s, packet) {
    if (current !== s || s.closed) return;
    if ((s.received += JSON.stringify(packet).length) > 65536) throw Error('连接响应超过限制');
    if(packet.type === 'challenge') {
      if(!/^[a-f0-9]{32}$/.test(packet.nonce || '')) throw Error('无效连接验证');
      s.signalStage = '已收到验证挑战'; diagnostics(s);
      send(s,{type:'apply',proof:ToupingAuth.proof(s.verifier,packet.nonce),application:s.application,nickname:s.nickname});
    } else if(packet.type === 'waiting_approval') {
      status('接入申请已提交，等待投送者接受…');
      s.awaitingApproval = true;
    } else if(packet.type === 'approved') {
      s.awaitingApproval = false;
      s.auditSession = packet.session_id;
      report(s, 'attempt');
      clearTimeout(s.timeout);
      s.timeout=setTimeout(()=>requestRelay(s),35000);
    } else if(packet.type === 'relay_failed') {
      // Each side independently waits for its own failed ICE attempt.
    } else if(packet.type === 'relay_denied') {
      fail(s,Error('直连失败，投屏者无法使用SVIP中转'));
    } else if(packet.type === 'relay_config') {
      if(!s.relayFailed || s.connected || s.relayEnabled) return;
      if(!Array.isArray(packet.urls)||packet.urls.length>2||!packet.urls.every(url=>typeof url==='string'&&url.startsWith('turn:49.233.174.254:3479?transport=')))throw Error('无效中转配置');
      s.pc.setConfiguration({...s.pc.getConfiguration(),iceServers:[{urls:packet.urls,username:packet.username,credential:packet.credential}],iceTransportPolicy:'relay'});
      s.relayEnabled=true; s.deadline=Date.now()+35000; s.relayAwaitingOffer=true; s.ice=[]; clearTimeout(s.timeout); send(s,{type:'relay_ready'});
      s.timeout=setTimeout(()=>fail(s,Error('服务器中转连接超时')),35000); status('正在连接服务器中转…');
    } else if (packet.type === 'offer') {
      s.paired=true; s.awaitingApproval=false; clearTimeout(s.timeout); s.deadline=Date.now()+35000; s.timeout=setTimeout(()=>requestRelay(s),35000); status(s.relayEnabled?'正在建立服务器中转…':'配对成功，正在检查设备直连…');
      for(const candidate of packet.sdp.match(/^a=candidate:.*$/gm) || []) tally(s.remoteCandidates,candidate.slice(2));
      diagnostics(s);
      s.cameraOffer = cameraOffer(packet.sdp);
      s.hasCameraTrack = !!s.cameraOffer;
      await s.pc.setRemoteDescription({type:'offer',sdp:packet.sdp}); s.relayAwaitingOffer=false;
      if (s.cameraOffer?.returnVideo) {
        const camera = s.pc.getTransceivers().find(t => t.mid === s.cameraOffer.mid);
        if (camera) camera.direction = 'sendrecv';
      }
      window.ToupingRoom?.prepare(s);
      for(const ice of s.ice.splice(0)) await s.pc.addIceCandidate(ice);
      await s.pc.setLocalDescription(await s.pc.createAnswer());
      if (current === s && !s.closed) syncCameraControls();
      // Native endpoints require this session marker for their split stereo audio.
      const answer = packet.sdp.includes('a=x-touping-audio:split-v1')
        ? s.pc.localDescription.sdp.replace('\r\nm=', '\r\na=x-touping-audio:split-v1\r\nm=') : s.pc.localDescription.sdp;
      send(s,{type:'answer',sdp:answer});
    } else if (packet.type === 'candidate') {
      if(s.relayEnabled && !packet.candidate.includes(' typ relay'))return;
      tally(s.remoteCandidates,packet.candidate); diagnostics(s);
      const ice = {candidate:packet.candidate,sdpMid:packet.mid,sdpMLineIndex:packet.line};
      if (s.pc.remoteDescription && !s.relayAwaitingOffer) await s.pc.addIceCandidate(ice); else s.ice.push(ice);
    } else if (packet.type === 'error') {
      s.signalStage = '配对服务已返回错误';
      if (packet.message === '未找到投屏，请检查邀请链接') s.safeEnd = '配对服务未找到该匹配码的在线发送端';
      else if (/密码|认证|验证/.test(packet.message || '')) s.safeEnd = '配对服务拒绝接入验证';
      else if (/队列|繁忙/.test(packet.message || '')) s.safeEnd = '配对服务繁忙或申请队列已满';
      else s.safeEnd = '配对服务返回其他错误';
      throw Error(packet.message || '未找到发送端');
    }
  }
  function browserDevice() {
    let id;
    try { id=localStorage.getItem('touping-browser-id'); } catch(_) {}
    if(!/^[a-f0-9]{32}$/.test(id || '')) {
      id=Array.from(crypto.getRandomValues(new Uint8Array(16)), x=>x.toString(16).padStart(2,'0')).join('');
      try { localStorage.setItem('touping-browser-id',id); } catch(_) {}
    }
    return {installation_id:id,platform:'browser',model:'Browser',os_version:'0',app_version:'1.4',app_build:'92-web'};
  }
  function report(s, event) {
    if(local || !/^[a-f0-9]{32}$/.test(s.auditSession || '')) return;
    const packet={role:'audit',route:'internet_code',session_id:s.auditSession,peer_role:'receiver',event,device:browserDevice()};
    if(event==='ended' && s.connectedAt!=null) packet.duration_ms=Math.floor(performance.now()-s.connectedAt);
    const url=new URL('./audit',location.href); url.protocol='wss:';
    const ws=new WebSocket(url);
    const timeout=setTimeout(()=>ws.close(),8000);
    ws.onopen=()=>ws.send(JSON.stringify(packet));
    ws.onmessage=()=>{clearTimeout(timeout); ws.close();};
    ws.onerror=()=>{clearTimeout(timeout); ws.close();};
  }
  async function publicJoin(s, code) {
    const digest=await crypto.subtle.digest('SHA-256',new TextEncoder().encode(code));
    const room=Array.from(new Uint8Array(digest),x=>x.toString(16).padStart(2,'0')).join('');
    const url=new URL('./signal',location.href); url.protocol='wss:';
    const ws=new WebSocket(url); s.ws=ws; s.signalStage='正在打开公网信令'; diagnostics(s);
    ws.onopen=()=>{ if(current!==s) return ws.close(); s.signalStage='公网信令已打开，正在查询发送端'; diagnostics(s); ws.send(JSON.stringify({role:'receiver',room,device:browserDevice(),protocol:2})); };
    ws.onmessage=event=>{ s.chain=s.chain.then(()=>receive(s,JSON.parse(event.data))).catch(error=>fail(s,error)); };
    // The pairing server deliberately closes once both peers report connected.
    // Some browsers emit an error as that short-lived signaling socket closes.
    ws.onerror=()=>{s.wsTransportError=true;};
    ws.onclose=event=>{
      s.wsCloseCode=event.code;
      s.chain=s.chain.then(()=>{
        if(current!==s || s.closed) return;
        if(s.connected) { diagnostics(s); return; }
        s.safeEnd=s.wsTransportError?'信令传输异常关闭':'信令在媒体连接前关闭';
        fail(s,Error(s.paired?'配对成功，但本次媒体连接失败，请查看直连/服务器中转诊断':'配对已结束，请确认发送端在线后重试'));
      });
    };
  }
  async function localJoin(s, code) {
    const challenge=await fetch('./challenge',{cache:'no-store',signal:s.abort.signal}).then(response=>response.json());
    const joined=await request('join',{code,challenge:challenge.id,proof:ToupingAuth.proof(s.verifier,challenge.nonce),application:s.application,nickname:s.nickname},s); s.id=joined.id;
    s.awaitingApproval=true; status('接入申请已提交，等待投送者接受…');
    while(current===s && !s.closed && !s.connected) {
      const batch=await request('poll',{id:s.id},s);
      for(const packet of batch.events) await receive(s,packet);
      if(!s.connected) await new Promise(resolve=>{s.retry=setTimeout(resolve,300);});
    }
  }
  $('join').addEventListener('submit', event => {
    event.preventDefault();
    const code=ToupingAuth.code($('code').value); if(!/^\d{6,36}$/.test(code)) return status('请输入6至36位数字匹配码');
    if(ToupingAuth.code($('code').value)!==profileCode)restoreProfile();
    rememberProfile();
    const password=$('password').value.normalize('NFC'), application=$('application').value.trim();
    if(Array.from(password).length<6 || Array.from(password).length>64 || /[\p{Cc}]/u.test(password)) return status('请填写6至64位连接密码');
    if(!application || Array.from(application).length>200 || new TextEncoder().encode(application).length>800) return status('请填写1至200字申请文字');
    if (current) stop(current);
    void connect({code, verifier:ToupingAuth.verifier(password,code), application,
      nickname:window.ToupingRoom?.nickname?.()||$('nickname').value.trim().slice(0,32)||'访客'}, true);
  });
  async function connect(admission, allowRecovery) {
    const {code, verifier, application, nickname} = admission;
    if(!window.RTCPeerConnection) return status('此浏览器不支持网页接收，请使用新版 Safari、Chrome 或 Edge');
    if(!local && !crypto.subtle) return status('请使用 HTTPS 地址及新版浏览器接收');
    let pc;
    try {pc=new RTCPeerConnection({iceServers:local?[]:[{urls:'stun:67.216.201.61:3478'},{urls:'stun:stun.cloudflare.com:3478'}]});}
    catch(_) {return status('浏览器无法建立直连，请检查网络权限或换用新版浏览器');}
    const counters=()=>({seen:new Set(),v4:0,v6:0,mdns:0});
    const s={pc,verifier,application,nickname,paired:false,localCandidates:counters(),remoteCandidates:counters(),stunErrors:0,
      abort:new AbortController(),chain:Promise.resolve(),pending:[],ice:[],messages:0,bytes:0,received:0,closed:false,connected:false};
    window.ToupingRoom?.attach(s);
    current=s; $('start').disabled=true; $('stop').disabled=false;
    status(allowRecovery?'正在连接发送端…':'网络中断，正在重新申请接收…');
    const stream=new MediaStream(); s.stream=stream;
    s.pc.createDataChannel('native-video-stats-v1',{negotiated:true,id:0,ordered:false,maxRetransmits:0});
    s.pc.ontrack=event=>{
      if(current!==s || s.closed) return;
      if (event.track.kind === 'video') {
        if (event.track.id === 'touping-camera-v1' ||
            (s.cameraOffer && event.transceiver?.mid === s.cameraOffer.mid) ||
            event.streams?.some(stream => stream.id === 'touping-camera-v1')) {
          showRemoteCamera(s, event.track);
          return;
        }
        s.screenMid = event.transceiver?.mid;
      }
      if(!stream.getTracks().includes(event.track))stream.addTrack(event.track);
      // Attach a populated stream: Safari may not activate an initially empty stream.
      $('video').srcObject=new MediaStream(stream.getTracks());
      $('play').disabled=false;
      // Optional audio metering must never prevent video playback.
      try {window.ToupingRoom?.track(s,stream);} catch(_) {s.meterError=true;}
      event.track.addEventListener('unmute',()=>{playVideo(s);diagnostics(s);},{signal:s.abort.signal});
      event.track.addEventListener('ended',()=>diagnostics(s),{signal:s.abort.signal});
      playVideo(s);mediaStatus(s);
    };
    for(const name of ['loadeddata','playing','resize','pause','waiting','error']) {
      $('video').addEventListener(name,()=>{
        if (current !== s || s.closed) return;
        if (name === 'playing') s.playError = '';
        if (name === 'pause') {
          s.previousVideoSample = null;
          s.stalledSamples = 0;
          s.videoDiagnosis = '';
        }
        mediaStatus(s);
      },{signal:s.abort.signal});
    }
    s.mediaClock=setInterval(()=>sampleMedia(s),2000);
    s.pc.onicecandidate=event=>{if(event.candidate) try {tally(s.localCandidates,event.candidate.candidate); diagnostics(s); send(s,{type:'candidate',candidate:event.candidate.candidate,mid:event.candidate.sdpMid,line:event.candidate.sdpMLineIndex});} catch(error){fail(s,error);}};
    s.pc.onicecandidateerror=event=>{s.stunErrors++; s.stunCode=event.errorCode; if(current===s) diagnostics(s);};
    s.pc.onicegatheringstatechange=()=>{if(current===s) diagnostics(s);};
    s.pc.oniceconnectionstatechange=()=>{if(current===s) mediaStatus(s);};
    s.pc.onconnectionstatechange=()=>{
      if(current!==s || s.closed) return;
      const state=s.pc.connectionState;
      if(state==='connected') {
        if (!s.connected) {
          s.connected = true;
          s.connectedAt = performance.now();
          report(s, 'connected');
          if (!local) { try {send(s,{type:'done'});} catch(error){fail(s,error);return;} }
          window.ToupingRoom?.ready(s);
        }
        clearTimeout(s.timeout);
        clearTimeout(s.disconnected);
        s.disconnected = null;
        clearInterval(s.clock);
        status(s.picture?'已连接 · 已收到画面':'已直连，等待首帧画面…');
        mediaStatus(s);
        void sampleMedia(s);
        syncCameraControls();
      } else if (state === 'failed' && !s.connected) {
        requestRelay(s);
      } else if (['failed','disconnected'].includes(state) && s.connected) {
        mediaStatus(s);
        if (s.disconnected != null) return;
        status('连接中断，正在等待网络恢复…');
        s.disconnected = setTimeout(() => {
          if (current !== s || s.closed || s.pc.connectionState === 'connected') return;
          if (allowRecovery && s.picture) {
            stop(s, '网络中断，正在重新申请接收…');
            void connect(admission, false);
          } else {
            fail(s,Error('连接已中断，请重新接收'));
          }
        }, 8000);
      }
    };
    s.deadline=Date.now()+340000;
    s.timeout=setTimeout(()=>fail(s,Error(s.paired?'获准接入后未能建立设备直连，请查看连接诊断':'连接或申请超时，请确认邀请链接、密码及投送者状态')),340000);
    s.clock=setInterval(()=>{if(current===s && !s.closed && !s.connected) {status(`${s.relayEnabled?'正在连接服务器中转':s.relayFailed?'直连失败，等待SVIP中转授权':s.awaitingApproval?'等待投送者接受接入申请':s.paired?'配对成功，正在检查直连':'正在连接发送端'}（剩余${Math.max(0,Math.ceil((s.deadline-Date.now())/1000))}秒）`); diagnostics(s);}},1000);
    diagnostics(s);
    try { if(local) await localJoin(s,code); else await publicJoin(s,code); } catch(error){fail(s,error);}
  }
  $('stop').onclick=()=>stop(current);
  $('play').onclick=$('resume-video').onclick=()=>{if(current)playVideo(current,true);};
  controlText($('resume-video'),'继续播放');
  const syncSound=()=>{
    const video=$('video'), muted=video.muted || video.volume===0;
    for(const id of ['speaker-sound']) {controlText($(id),muted?'声音已关闭':'声音已开启');$(id).setAttribute('title',muted?t('开启声音'):t('关闭声音'));$(id).setAttribute('aria-pressed',String(!muted));$(id).setAttribute('data-active',String(!muted));}
  };
  const toggleSound=()=>{
    const video=$('video');
    if(video.muted || video.volume===0) {video.muted=false;if(video.volume===0)video.volume=1;} else video.muted=true;
    syncSound();if(!video.muted && current && video.srcObject)playVideo(current,true);
  };
  $('video').muted=readPreference('touping-speaker-muted','false')==='true';
  const rememberedVolume=Number(readPreference('touping-speaker-volume','1'));
  $('video').volume=Number.isFinite(rememberedVolume)?Math.max(0,Math.min(1,rememberedVolume)):1;
  $('video').addEventListener('volumechange',()=>{syncSound();writePreference('touping-speaker-muted',String($('video').muted));writePreference('touping-speaker-volume',String($('video').volume));});
  $('speaker-sound').onclick=toggleSound;syncSound();
  const setPageFullscreen = enabled => {
    document.documentElement.classList.toggle('watch-fullscreen', enabled);
    controlText($('fullscreen'), enabled ? '退出全屏' : '全屏观看');
  };
  const maximize = async (automatic = false, session = current) => {
    const video = $('video');
    if (document.documentElement.classList.contains('watch-fullscreen')) {
      if (!automatic) {setPageFullscreen(false);resumeWatching();}
      return;
    }
    try {
      if (document.fullscreenElement) {
        if (!automatic) await document.exitFullscreen();
        return;
      }
      if (video.webkitDisplayingFullscreen) {
        if (!automatic) video.webkitExitFullscreen();
        return;
      }
      if ($('viewer').requestFullscreen) {
        try { await $('viewer').requestFullscreen(); return; }
        catch (_) { /* Try the platform player before using the page viewport. */ }
      }
      if (session?.hasCameraTrack && current === session && !session.closed) {setPageFullscreen(true);return;}
      if (video.webkitEnterFullscreen) { video.webkitEnterFullscreen(); return; }
      if (video.webkitRequestFullscreen) { video.webkitRequestFullscreen(); return; }
    } catch (_) { /* Native fullscreen may require a user gesture. */ }
    if (current === session && (!automatic || session && !session.closed)) setPageFullscreen(true);
  };
  $('fullscreen').onclick = () => maximize();
  document.addEventListener('keydown', event => {
    if (event.key === 'Escape' && document.documentElement.classList.contains('watch-fullscreen')) {
      setPageFullscreen(false);
      resumeWatching();
    }
  });
  document.addEventListener('fullscreenchange', () => {if (!document.fullscreenElement) resumeWatching();});
  $('video').addEventListener('webkitendfullscreen', resumeWatching);
  // Keep a visible entry even when native media controls hide their route button.
  const castVideo=$('cast-video'), video=$('video');
  const syncCast=()=>{
    const active=!!video.webkitCurrentPlaybackTargetIsWireless || video.remote?.state==='connected';
    castVideo.setAttribute('aria-pressed',String(active));
    castVideo.setAttribute('data-active',String(active));
  };
  castVideo.onclick=async()=>{
    try {
      if(typeof video.webkitShowPlaybackTargetPicker==='function') {video.webkitShowPlaybackTargetPicker();return;}
      if(video.remote && typeof video.remote.prompt==='function') {await video.remote.prompt();return;}
      status('当前浏览器未开放视频投屏选择，请使用系统的屏幕镜像。');
    } catch(_) {status('未能选择投屏设备；请检查系统设备是否可用，当前视频也可能不支持转投。');}
  };
  video.addEventListener('webkitcurrentplaybacktargetiswirelesschanged',syncCast);
  if(video.remote)for(const event of ['connect','disconnect'])video.remote.addEventListener(event,syncCast);
  syncCast();
  const cameraPreview = $('camera-preview'), cameraDevice = $('camera-device');
  const cameraTest = $('camera-test'), cameraShare = $('camera-share'), cameraQuick = $('camera-share-quick');
  let previewRequest = 0, cameraMode = '', cameraSender;
  function currentCameraSender() {
    const s = current;
    if (!s?.connected || !s.cameraOffer?.returnVideo || s.closed) return null;
    const transceiver = s.pc.getTransceivers().find(t => t.mid === s.cameraOffer.mid);
    return ['sendrecv','sendonly'].includes(transceiver?.currentDirection) ? transceiver.sender : null;
  }
  function syncCameraControls() {
    const sender = currentCameraSender();
    for (const button of [cameraShare,cameraQuick]) {
      button.disabled = !sender;
      button.setAttribute('aria-pressed',String(cameraMode === 'share'));
      button.setAttribute('data-active',String(cameraMode === 'share'));
      controlText(button,cameraMode === 'share'?'摄像已开启':'摄像已关闭');
    }
    cameraTest.setAttribute('aria-pressed',String(cameraMode === 'test'));
    cameraTest.setAttribute('data-active',String(cameraMode === 'test'));
    controlText(cameraTest,cameraMode === 'test'?'停止测试':'测试摄像');
  }
  function cameraStatus(text) {
    $('camera-status').textContent = text;
    $('camera-quick-status').textContent = text;
  }
  function stopCameraPreview() {
    previewRequest++;
    cameraPreview.srcObject?.getTracks().forEach(track => track.stop());
    cameraPreview.srcObject = null;
    cameraPreview.hidden = true;
    cameraMode = '';
    if (cameraSender) void cameraSender.replaceTrack(null).catch(() => {});
    cameraSender = null;
    syncCameraControls();
  }
  async function startCameraPreview(mode) {
    stopCameraPreview();
    const request = previewRequest;
    const devices = navigator.mediaDevices;
    const sender = mode === 'share' ? currentCameraSender() : null;
    cameraStatus('');
    if (mode === 'share' && !sender) return;
    if (!devices?.getUserMedia) {
      cameraStatus('浏览器需要 HTTPS 才能打开摄像。请使用投送者提供的公网接收地址。');
      return;
    }
    cameraMode = mode;
    syncCameraControls();
    try {
      const stream = await devices.getUserMedia({audio:false,video:{
        width:{ideal:640,max:640},height:{ideal:480,max:480},frameRate:{ideal:12,max:15},
        ...(cameraDevice.value ? {deviceId:{exact:cameraDevice.value}} : {})
      }});
      if (request !== previewRequest) {stream.getTracks().forEach(track => track.stop());return;}
      cameraPreview.srcObject = stream;
      if (sender) {
        cameraSender = sender;
        await sender.replaceTrack(stream.getVideoTracks()[0]);
        if (request !== previewRequest) return;
        const parameters = sender.getParameters();
        if (parameters.encodings?.length) {
          parameters.encodings[0].maxBitrate = 250000;
          parameters.encodings[0].maxFramerate = 15;
          await sender.setParameters(parameters).catch(() => {});
        }
      }
      if (request !== previewRequest) return;
      cameraPreview.hidden = false;
      stream.getVideoTracks()[0].addEventListener('ended', () => {
        if (request === previewRequest) stopCameraPreview();
      }, {once:true});
      const list = await devices.enumerateDevices().catch(() => []);
      if (request !== previewRequest || !list.length) return;
      const selection = cameraDevice.value;
      cameraDevice.replaceChildren(new Option(t('系统默认'),''));
      for (const device of list.filter(device => device.kind === 'videoinput')) {
        cameraDevice.add(new Option(device.label || '摄像', device.deviceId));
      }
      if (Array.from(cameraDevice.options).some(option => option.value === selection)) cameraDevice.value = selection;
    } catch (_) {
      if (request !== previewRequest) return;
      stopCameraPreview();
      cameraStatus('无法打开摄像，请检查设备和浏览器权限。');
    }
  }
  cameraTest.onclick = () => cameraMode === 'test' ? stopCameraPreview() : void startCameraPreview('test');
  cameraQuick.onclick = cameraShare.onclick = () => cameraMode === 'share' ? stopCameraPreview() : void startCameraPreview('share');
  cameraDevice.onchange = () => {if (cameraMode) void startCameraPreview(cameraMode);};

  const cameraWindow = $('camera-window'), remoteCamera = $('remote-camera'), cameraHandle = $('camera-handle');
  let cameraFrame, cameraTimer, cameraVisible = false, cameraCollapsed = false, drag;
  function refreshCameraWindow() {
    cameraWindow.hidden = !cameraVisible || cameraCollapsed;
    cameraWindow.inert = cameraWindow.hidden;
    $('camera-show').hidden = !cameraVisible || !cameraCollapsed;
  }
  function clearRemoteCamera() {
    if (cameraFrame != null) remoteCamera.cancelVideoFrameCallback?.(cameraFrame);
    cameraFrame = null;
    clearTimeout(cameraTimer);
    remoteCamera.srcObject = null;
    cameraVisible = cameraCollapsed = false;
    refreshCameraWindow();
  }
  function showRemoteCamera(s, track) {
    clearRemoteCamera();
    s.hasCameraTrack = true;
    remoteCamera.srcObject = new MediaStream([track]);
    const onFrame = () => {
      if (current !== s || s.closed || track.readyState === 'ended') return;
      cameraVisible = true;
      refreshCameraWindow();
      clearTimeout(cameraTimer);
      cameraTimer = setTimeout(() => {cameraVisible = false;refreshCameraWindow();}, 3000);
      cameraFrame = remoteCamera.requestVideoFrameCallback?.(onFrame);
    };
    if (remoteCamera.requestVideoFrameCallback) cameraFrame = remoteCamera.requestVideoFrameCallback(onFrame);
    else remoteCamera.addEventListener('timeupdate', onFrame, {signal:s.abort.signal});
    track.addEventListener('ended', clearRemoteCamera, {signal:s.abort.signal});
    void remoteCamera.play().catch(() => {});
  }
  $('camera-collapse').onclick = () => {cameraCollapsed = true;refreshCameraWindow();};
  $('camera-show').onclick = () => {cameraCollapsed = false;refreshCameraWindow();};
  function moveCamera(x,y) {
    const viewer = $('viewer');
    cameraWindow.style.left = Math.max(0,Math.min(x,viewer.clientWidth-cameraWindow.offsetWidth))+'px';
    cameraWindow.style.top = Math.max(0,Math.min(y,viewer.clientHeight-cameraWindow.offsetHeight))+'px';
    cameraWindow.style.right = cameraWindow.style.bottom = 'auto';
  }
  cameraHandle.onpointerdown = event => {
    cameraHandle.setPointerCapture(event.pointerId);
    drag = {id:event.pointerId,x:event.clientX-cameraWindow.offsetLeft,y:event.clientY-cameraWindow.offsetTop};
  };
  cameraHandle.onpointermove = event => {
    if (drag?.id === event.pointerId) moveCamera(event.clientX-drag.x,event.clientY-drag.y);
  };
  cameraHandle.onlostpointercapture = () => {drag = null;};
  cameraHandle.onkeydown = event => {
    const delta = {ArrowLeft:[-16,0],ArrowRight:[16,0],ArrowUp:[0,-16],ArrowDown:[0,16]}[event.key];
    if (!delta) return;
    event.preventDefault();
    moveCamera(cameraWindow.offsetLeft+delta[0],cameraWindow.offsetTop+delta[1]);
  };
  new ResizeObserver(() => {
    if (!cameraWindow.hidden && cameraWindow.style.left) moveCamera(cameraWindow.offsetLeft,cameraWindow.offsetTop);
  }).observe($('viewer'));
  window.addEventListener('pagehide',()=>{stopCameraPreview();stop(current);});
})();
