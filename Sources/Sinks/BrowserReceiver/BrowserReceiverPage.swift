import Foundation

/// 自建浏览器接收端的网页（`BrowserHTTPListener` 把它发给车机/电脑浏览器）。
///
/// 与 `BrowserReceiverSession`/`BrowserWire` 对应的客户端：WebSocket `/stream`、文本 = JSON 控制、
/// 二进制 = 媒体（首字节操作码：1/2 视频关键/差分帧 Annex-B，3 音频 PCM，4/5/6 fMP4 init/关键/差分片段）。
///
/// 两条解码路径，页面自己选并在 `ready.decoder` 里告诉手机：
/// - **WebCodecs**（首选）：Annex-B 直解画到 canvas。只在安全上下文（HTTPS / localhost）可用。
/// - **MSE**（回退）：手机把 H.264 / H.265 复用成 fMP4，`<video>` + MediaSource 播放。局域网 `http://IP` 打开
///   （非安全上下文）或老浏览器走这条。URL 加 `?decoder=mse` / `?decoder=webcodecs` 可强制指定。
///
/// 脚本刻意只用老语法（`var`/`function`，不用箭头函数、async/await、可选链）：MSE 回退面向的正是
/// 老车机 WebView，一个语法错误就会让整页失效。
///
/// 本页不在 Swift 单测里跑；由 `Tools/browser-e2e` 用真 Chrome 端到端验证（两条路径、触控映射、重连）。
public enum BrowserReceiverPage {
    public static let contentType = "text/html; charset=utf-8"

    /// 这一版页面的记号：页面原文算出来的 8 位十六进制数，页面改一个字它就变。
    ///
    /// 手机在每条连接开头的问候里带上它，页面自己身上也带着一份（原文里的 `@PAGE@` 换成它）。两边对不上，
    /// 说明手机上的 App 更新过、车机 / 电脑上开着的这一页还是旧的——页面自己重新载入一次，不用人去刷新。
    public static let version: String = {
        // FNV-1a（32 位）：只要「原文变了它就变」和「每个平台算出来一样」，不是拿来防谁的。
        var hash: UInt32 = 2_166_136_261
        for byte in template.utf8 {
            hash ^= UInt32(byte)
            hash = hash &* 16_777_619
        }
        let hex = String(hash, radix: 16)
        return String(repeating: "0", count: 8 - hex.count) + hex
    }()

    /// 发给浏览器的页面：原文里的记号位置填上 `version`。
    public static let html: String = template.replacingOccurrences(of: "@PAGE@", with: version)

    /// 页面原文。`@PAGE@` 是放这一版记号的位置。
    static let template = """
        <!doctype html><html lang="zh"><head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no">
        <title>CastLink 投屏</title>
        <link rel="icon" href="data:,">
        <style>
          html,body{margin:0;height:100%;background:#000;overflow:hidden;touch-action:none;
            -webkit-user-select:none;user-select:none;-webkit-touch-callout:none}
          #stage{position:absolute;left:0;top:0;width:100%;height:100%}
          #v,#mv{position:absolute;left:0;top:0;width:100%;height:100%;object-fit:contain;background:#000}
          #mv{display:none}
          #s{position:absolute;left:8px;top:8px;color:#9f9;font:12px monospace;opacity:.75;
            pointer-events:none;text-shadow:0 0 2px #000}
          #s.quiet{display:none}
          #dim{position:absolute;left:0;top:0;right:0;bottom:0;background:rgba(0,0,0,.55);display:none;pointer-events:none}
          #card,#snd{font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,"Noto Sans","Helvetica Neue",Arial,
            "PingFang SC","Noto Sans CJK SC","Microsoft YaHei",sans-serif}
          #card{position:absolute;left:50%;top:50%;-webkit-transform:translate(-50%,-50%);transform:translate(-50%,-50%);
            width:80%;max-width:760px;box-sizing:border-box;padding:3vmin 4vmin;border-radius:2.4vmin;display:none;
            background:rgba(28,28,30,.9);color:#fff;text-align:center;font-size:3.4vmin;line-height:1.4;pointer-events:none}
          #card .t{font-size:4.6vmin;font-weight:600;line-height:1.25}
          #card .d{margin-top:1.4vmin;color:rgba(235,235,245,.75)}
          #card .h{margin-top:1.4vmin;color:rgba(235,235,245,.6);font-size:2.8vmin}
          #snd{position:absolute;left:50%;bottom:5vmin;-webkit-transform:translateX(-50%);transform:translateX(-50%);
            display:none;border:0;border-radius:999px;padding:2vmin 4.4vmin;background:rgba(28,28,30,.9);color:#fff;
            font-size:3.4vmin;font-weight:600;cursor:pointer}
          #snd svg{width:3.6vmin;height:3.6vmin;vertical-align:-.6vmin;margin-right:1.4vmin}
        </style></head><body>
        <div id="stage"><canvas id="v"></canvas><video id="mv" muted autoplay playsinline></video></div>
        <div id="dim"></div>
        <div id="card" role="status" aria-live="polite"><div class="t" id="ct"></div><div class="d" id="cd"></div><div class="h" id="ch"></div></div>
        <button id="snd" type="button"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M11 5 6 9H2v6h4l5 4z"/><path d="M15.5 8.5a5 5 0 0 1 0 7M19 5a10 10 0 0 1 0 14"/></svg><span id="sndt"></span></button>
        <div id="s">连接中…</div>
        <script>
        (function(){
          'use strict';
          var cv=document.getElementById('v'), mv=document.getElementById('mv');
          var stage=document.getElementById('stage'), st=document.getElementById('s');
          var ctx=cv.getContext('2d');
          var stats={connects:0, framesIn:0, framesShown:0, appended:0, seeks:0, trims:0, abandoned:0, recovers:0, errors:[]};
          // 向手机自报的数从这条连接算起：连上那一刻记下各个累计数（见 connect），自报时减掉。页面一直开着的话，
          // 上面那几个累计数是从打开页面算起的；重连之后、手机停了又开一趟之后照报累计数，手机那头的记录里就成了
          // 「这一趟一幅画面都没给它，它却说收到了几千帧」，「连上了、一帧都没收到」也就看不出来（真机记录里见过）。
          // 出错的次数另有一条规矩：只算还没向手机报过的。解码出错的那一下连接当场就不要了，来不及报，要到下一条
          // 连接上才报得出去——所以不是「这条连接上出的」；更早的、已经报过的不再带着。
          var reportBase={framesIn:0, shown:0, audio:0, errors:0, fit:0}, errorsTotal=0, errorsTold=0;
          // 「按帧到的间隔，屏上最多画得下几帧」：一帧到了之后不到一个刷新周期（按每秒刷新 60 次算）下一帧又到，
          // 中间那一帧只来得及画一部分工夫——按离上一帧隔了这个周期的几成算，隔够一个周期算一整帧。拿它和上屏的
          // 帧数比，手机那头的记录才分得出「本来就画不下」（画面每秒 60 帧挤着来）和「浏览器收到了没画」
          // （处理器紧的时候 MSE 这条路会这样，真 Chrome 里量到过只画八成）。
          var fitFrames=0, lastArrival=0;
          function arrived(){
            var now=performance.now();
            fitFrames+=lastArrival?Math.min(1,(now-lastArrival)*0.06):1;
            lastArrival=now;
          }
          stats.keysAsked=0; stats.keyJumps=0;
          function status(t){ st.textContent=t; }
          function fail(t){ errorsTotal++; stats.errors.push(t); if(stats.errors.length>20) stats.errors.shift(); status(t); }

          // ---- 给人看的那一层：没有实时画面时，居中一张大字卡片说清现在怎样、该做什么 ----
          // 上面那行技术状态（#s）是给开发与自动化测试看的，平时不显示；URL 加 ?debug=1 常显。
          var cardEl=document.getElementById('card'), dimEl=document.getElementById('dim'), snd=document.getElementById('snd');
          var titleEl=document.getElementById('ct'), detailEl=document.getElementById('cd'), hintEl=document.getElementById('ch');
          var debug=/[?&]debug=1(&|$)/.test(location.search);
          // 画面怎么放进窗口。'native'（默认）：原始大小——一个画面像素正好一个屏幕像素，居中，四周留黑；
          // 窗口放不下才等比缩小（不缩就看不全）。'fit'：等比缩放到铺满，窗口比画面大时画面被拉大，字和线条
          // 会软，所以不是默认；地址里加 ?size=fit 才用。
          var sizeMode=/[?&]size=fit(&|$)/.test(location.search)?'fit':'native';
          // 画面多大跟不跟这一页的屏幕走：手机可以按「该听的那位观众」的屏幕像素出画面（最先连上的那一位）。
          // 只是来看的、自动跑的观众在地址里加 ?follow=0，不由它替用户定尺寸。
          var follows=!/[?&]follow=0(&|$)/.test(location.search);
          var T=/^zh/i.test(navigator.language||'zh')?{
            waiting:'正在连接手机', waitingSub:'在手机的 CastLink 中轻点「开始投屏」（投屏协议选择「浏览器」），画面将显示在此处。',
            waitingHint:'超过 10 秒仍未连接时，请确认车机与手机处于同一网络，且手机上的 CastLink 正在投屏。',
            ready:'已连接手机，等待画面', readySub:'手机正在连接车载界面，画面就绪后将显示在此处。', resuming:'正在恢复画面',
            notStarted:'本次投屏未能开始', notStartedSub:'请在手机的 CastLink 中查看未能开始的原因，然后再次轻点「开始投屏」。此页面将自动重新连接。',
            stopped:'投屏已停止', stoppedSub:'在手机的 CastLink 中再次轻点「开始投屏」，此页面将自动重新连接。',
            resizing:'正在按此屏幕调整画面', resizingSub:'画面将在数秒后自动恢复。',
            lost:'连接中断，正在重新连接', lostSub:'重新连接前，此处显示的是断开前的最后一帧。',
            lostHint:'超过 10 秒仍未连接时，请确认车机与手机仍处于同一网络，且手机上的 CastLink 仍在投屏。',
            cannot:'此浏览器无法播放当前画面', h265:'画面为 H.265 编码，此浏览器不支持解码。',
            unsupportedCodec:'此浏览器不支持当前视频编码：',
            unsupported:'此浏览器无法播放视频', unsupportedSub:'请更新浏览器，或换用其他浏览器。',
            sound:'开启声音'
          }:{
            waiting:'Connecting to your phone',
            waitingSub:'In CastLink on your phone, tap “Start Casting” (with Cast Protocol set to “Browser”) and the picture will appear here.',
            waitingHint:'If it is still not connected after 10 seconds, make sure the car and the phone are on the same network and CastLink is casting.',
            ready:'Connected. Waiting for the picture.', readySub:'Your phone is connecting to the in-car interface. The picture shows up here as soon as it is ready.',
            notStarted:'This cast didn’t start', notStartedSub:'In CastLink on your phone, see why it didn’t start, then tap “Start Casting” again. This page reconnects by itself.',
            stopped:'Casting stopped', stoppedSub:'Tap “Start Casting” again in CastLink on your phone and this page reconnects by itself.',
            resizing:'Adjusting the picture to this screen', resizingSub:'The picture will be back in a few seconds.',
            resuming:'Getting the picture back',
            lost:'Connection lost. Reconnecting.', lostSub:'Until it reconnects, this is the last frame before the connection dropped.',
            lostHint:'If it is still not connected after 10 seconds, make sure the car and the phone are still on the same network and CastLink is still casting.',
            cannot:'This browser can’t play the current picture', h265:'The picture is encoded as H.265, which this browser can’t decode.',
            unsupportedCodec:'This browser does not support the current video codec: ',
            unsupported:'This browser can’t play video', unsupportedSub:'Update this browser or use a different one.',
            sound:'Turn On Sound'
          };
          document.getElementById('sndt').textContent=T.sound;
          // liveVideo：这条连接上已经出过画面（haveVideo 跨重连保留，可能是断开前停住的那一帧）。
          // endCode：手机说这一次投屏收场了（'not-started' 一帧都没出过 / 'stopped' 出过画面）；重新连上之前一直照它说。
          // castVideo：上一次收场之后这一页放过画面没有。手机那头「出没出过画面」是按一条会话算的，中途重连过
          // （手机离开网络又回来）就是新的一条：新的这条还没出画面就收场，手机会说 'not-started'——可这一页
          // 前面明明放过，对着看过画面的人说「本次投屏未能开始」是错的，照「已停止」说。
          // resizing：手机说画面要换个尺寸、这条会话拆了马上重来（收到 end，代号 'resizing'）。不是收场：说
          // 「正在按此屏幕调整画面」，一直说到新画面出来；10 秒还没连回来就当它其实停了（恰好那一刻手机上点了停止，
          // 手机那头分不出来）。
          var liveVideo=false, lostAt=0, unsupported=false, noticeCode='', endCode='', castVideo=false;
          // saidEnd：手机在眼下这条连接上说过 end 了（不管哪一种）。新连接连上时清掉。见 gotLive。
          var saidEnd=false;
          var resizing=false, resizeTimer=0;
          function resizeOver(){ resizing=false; if(resizeTimer){ clearTimeout(resizeTimer); resizeTimer=0; } }
          function showCard(title,detail,hint,dimmed){
            titleEl.textContent=title; detailEl.textContent=detail||''; hintEl.textContent=hint||'';
            detailEl.style.display=detail?'block':'none'; hintEl.style.display=hint?'block':'none';
            cardEl.style.display='block'; dimEl.style.display=dimmed?'block':'none';
          }
          function render(){
            var open=!!(ws&&ws.readyState===1), late=lostAt>0&&Date.now()-lostAt>10000;
            st.className=debug?'':'quiet';
            if(unsupported) showCard(T.unsupported,T.unsupportedSub,'',false);
            else if(notice) showCard(T.cannot,(noticeCode==='h265-unsupported'||noticeCode==='mse-h264-only')?T.h265:notice,'',haveVideo);
            else if(endCode) showCard(endCode==='not-started'?T.notStarted:T.stopped,endCode==='not-started'?T.notStartedSub:T.stoppedSub,'',haveVideo);
            else if(open&&liveVideo){ cardEl.style.display='none'; dimEl.style.display='none'; }
            else if(resizing) showCard(T.resizing,T.resizingSub,'',haveVideo);
            else if(open) showCard(haveVideo?T.resuming:T.ready,haveVideo?'':T.readySub,'',haveVideo);
            else if(haveVideo) showCard(T.lost,T.lostSub,late?T.lostHint:'',true);
            else showCard(T.waiting,T.waitingSub,late?T.waitingHint:'',false);
            snd.style.display=(open&&liveVideo&&audioBlocked&&!(actx&&actx.state==='running'))?'block':'none';
          }
          function cannotPlay(reason,detail){ fail(reason); notice=detail||reason; noticeCode=''; render(); }
          // 一帧上屏了。手机在这条连接上已经说过「收场」或者「要换尺寸重来」（saidEnd）、或者连接已经不在了，
          // 之后才上屏的是解码器里还排着的旧帧（刚连上就拿到一整段留着的画面、紧跟着手机说要换尺寸的时候最常见）：
          // 屏上确实有画面了（haveVideo），但不算这条连接「出了画面」——算的话，刚说的「正在按此屏幕调整画面」
          // 会被它冲掉，连接一关就成了「连接断开，正在重连」；「这一次投屏放过画面没有」（castVideo）也跟着记错。
          function gotLive(){
            haveVideo=true;
            if(saidEnd||!(ws&&ws.readyState===1)){ render(); return; }
            castVideo=true;
            if(!liveVideo){ liveVideo=true; lostAt=0; if(resizing) resizeOver(); render(); }
          }

          // ---- 选解码路径 ----
          var forced=(/[?&]decoder=(mse|webcodecs)(&|$)/.exec(location.search)||[])[1];
          var canWC=!!(window.VideoDecoder&&window.EncodedVideoChunk);
          var MS=window.MediaSource||window.WebKitMediaSource;
          var canMSE=false;
          try{ canMSE=!!(MS&&MS.isTypeSupported&&MS.isTypeSupported('video/mp4; codecs="avc1.42E01E"')); }catch(e){}
          var decoderKind=forced||(canWC?'webcodecs':'mse');
          if(decoderKind==='webcodecs'&&!canWC) decoderKind=canMSE?'mse':'none';
          if(decoderKind==='mse'&&!canMSE) decoderKind=canWC?'webcodecs':'none';
          var h265ok=false, wcCodec='';

          var viewer='';
          try{ viewer=localStorage.getItem('clViewer')||''; }catch(e){}
          if(!viewer){
            viewer=(window.crypto&&crypto.randomUUID)?crypto.randomUUID():('v'+Math.random().toString(16).slice(2));
            try{ localStorage.setItem('clViewer',viewer); }catch(e){}
          }

          // 这一页是哪一版（手机在问候里也报它那一版；对不上就重新载入，见收到 hello 的地方）。
          var PAGE='@PAGE@';
          var ws=null, retryTimer=0, fastRetry=false, quickRetries=0, fmt=null, notice='', clockOffset=0, haveVideo=false;
          var placed='fit', placedAs='';
          // 连着的这条连接上，问候了几句还没有任何回音；正在连的那一条是什么时候开始连的。
          var unanswered=0, connectStarted=0;

          // ---- WebCodecs 路径：Annex-B 直解（不给 description 即 annexb 模式）----
          var dec=null, needKey=true;
          function hex2(x){ return ('0'+x.toString(16)).slice(-2); }
          // 从关键帧里的 SPS(NAL 类型 7) 取 avc1 的 codecs 串；取不到用保守默认。
          function avcCodec(u8){
            for(var i=0;i+6<u8.length;i++){
              if(u8[i]===0&&u8[i+1]===0&&u8[i+2]===1&&(u8[i+3]&0x1f)===7){
                return 'avc1.'+hex2(u8[i+4])+hex2(u8[i+5])+hex2(u8[i+6]);
              }
            }
            return 'avc1.42E01F';
          }
          // 从关键帧里的 HEVC SPS(NAL 类型 33) 按 RBSP 前 13 字节算 RFC 6381 hvc1 串；取不到用保守默认。
          function hvcCodec(u8){
            for(var i=0;i+5<u8.length;i++){
              if(u8[i]===0&&u8[i+1]===0&&u8[i+2]===1&&((u8[i+3]>>1)&0x3f)===33){
                var r=[], j=i+5, z=0;
                while(j<u8.length&&r.length<13){
                  var b=u8[j++];
                  if(z===2&&b===3){ z=0; continue; }
                  if(z>=2&&b===1) break;
                  r.push(b); z=b===0?z+1:0;
                }
                if(r.length<13) break;
                var sp=['','A','B','C'][(r[1]>>6)&3], tier=(r[1]&0x20)?'H':'L', prof=r[1]&0x1f;
                var cf=((r[2]<<24)|(r[3]<<16)|(r[4]<<8)|r[5])>>>0, rev=0, k;
                for(k=0;k<32;k++){ if((cf>>>k)&1) rev=(rev|((1<<(31-k))>>>0))>>>0; }
                var out='hvc1.'+sp+prof+'.'+rev.toString(16).toUpperCase()+'.'+tier+r[12];
                var last=11; while(last>=6&&r[last]===0) last--;
                for(k=6;k<=last;k++) out+='.'+r[k].toString(16).toUpperCase();
                return out;
              }
            }
            return 'hvc1.1.6.L123.B0';
          }
          function fit(w,h){ if(cv.width!==w||cv.height!==h){ cv.width=w; cv.height=h; place(); } }
          // 把画面摆进窗口（见 sizeMode）。原始大小时：元素按画面的像素数定大小，再整个缩到「÷ 设备像素比」，
          // 左上角挪到整的屏幕像素上——大小对了、位置落在半个像素上，浏览器还是会插值。缩和挪都用变换做，不写成
          // CSS 的宽高和位置：设备像素比带小数时（1.25、1.5）那些数不是整的 CSS 像素，排版会把它们凑到 1/64，
          // 画面就差出一个像素的边。放不下（或者是 fit）就交还给样式表里的铺满。
          function place(){
            var mse=decoderKind==='mse', el=mse?mv:cv, w=mse?mv.videoWidth:cv.width, h=mse?mv.videoHeight:cv.height;
            var dpr=window.devicePixelRatio||1, vw=Math.round(window.innerWidth*dpr), vh=Math.round(window.innerHeight*dpr);
            var natural=sizeMode==='native'&&w&&h&&w<=vw&&h<=vh, st=el.style;
            // 和上一次摆的一样就不动（每秒会来问一次，见 watchPixelRatio 那里）。
            var as=(mse?'m':'c')+(natural?[w,h,vw,vh,dpr].join(','):'');
            if(as===placedAs) return;
            placedAs=as; placed=natural?'native':'fit';
            var move=natural?'translate('+(Math.floor((vw-w)/2)/dpr)+'px,'+(Math.floor((vh-h)/2)/dpr)+'px) scale('+(1/dpr)+')':'';
            st.width=natural?w+'px':''; st.height=natural?h+'px':'';
            st.webkitTransformOrigin=st.transformOrigin=natural?'0 0':'';
            st.webkitTransform=st.transform=move;
          }
          function closeDecoder(){
            if(dec){ try{ if(dec.state!=='closed') dec.close(); }catch(e){} dec=null; }
            needKey=true;
          }
          function setupDecoder(firstKey){
            var codec=(fmt&&fmt.codec==='hvc1')?hvcCodec(firstKey):avcCodec(firstKey);
            wcCodec=codec;
            closeDecoder();
            try{
              var mine=new VideoDecoder({
                output:function(f){
                  try{
                    if(dec!==mine) return;
                    fit(f.displayWidth||f.codedWidth, f.displayHeight||f.codedHeight);
                    ctx.drawImage(f,0,0,cv.width,cv.height); stats.framesShown++; gotLive();
                  } finally { f.close(); }
                },
                error:function(e){ if(dec===mine){ fail('解码出错：'+(e&&e.message)); recover(); } }
              });
              // optimizeForLatency：不为吞吐攒帧。否则画面一静止，最后几帧会卡在解码器里出不来。
              mine.configure({codec:codec, optimizeForLatency:true});
              dec=mine;
            }catch(e){ dec=null; cannotPlay('解码器不支持 '+codec, T.unsupportedCodec+codec); }
          }
          function decodeVideo(u8,isKey,ts){
            if(notice) return;
            if(!dec){ if(!isKey) return; setupDecoder(u8); if(!dec) return; }
            if(dec.state!=='configured') return;
            if(needKey&&!isKey) return;
            // 解码持续跟不上输入：积压只会越来越旧，断开重来（重连会拿到新的关键帧）。
            // 阈值放到几秒的量：页面被挂起后恢复时的一次性突发不算，那种很快就消化掉了。
            if(dec.decodeQueueSize>300){ fail('解码积压'); recover(); return; }
            try{
              dec.decode(new EncodedVideoChunk({type:isKey?'key':'delta', timestamp:ts, data:u8}));
              needKey=false;
            }catch(e){ fail('解码失败：'+(e&&e.message)); recover(); }
          }

          // ---- MSE 路径：fMP4 → MediaSource ----
          var ms=null, sb=null, msUrl='', mseCodec='', queue=[], keyTimes=[];
          // sinceKey：上一个关键帧之后又追加了多少帧。wantKey：向手机要了一个关键帧、还没到（要的那一刻，毫秒）。
          // keyJump：要来的那个关键帧已经进了缓冲，它在时间线上的位置（下一次 pump 跳过去）；没有是 -1。
          var sinceKey=0, wantKey=0, keyJump=-1;
          function resetMSE(){
            queue=[]; keyTimes=[]; mseCodec=''; sinceKey=0; wantKey=0; keyJump=-1;
            if(sb){ try{ sb.removeEventListener('updateend',pump); }catch(e){} }
            sb=null; ms=null;
            if(msUrl){ try{ URL.revokeObjectURL(msUrl); }catch(e){} msUrl=''; }
            try{ mv.removeAttribute('src'); mv.load(); }catch(e){}
          }
          function setupMSE(codec){
            resetMSE();
            var mime='video/mp4; codecs="'+codec+'"', ok=false;
            try{ ok=MS.isTypeSupported(mime); }catch(e){}
            if(!ok){ cannotPlay('此浏览器的 MSE 不支持 '+codec, T.unsupportedCodec+codec); return; }
            var mine=new MS();
            ms=mine; mseCodec=codec; msUrl=URL.createObjectURL(mine); mv.src=msUrl;
            mine.addEventListener('sourceopen',function(){
              if(ms!==mine||sb) return;
              try{
                sb=mine.addSourceBuffer(mime);
                // sequence：每片紧接上一片，不看片内时间戳——丢片/重连都不会在时间线上留洞。
                try{ sb.mode='sequence'; }catch(e){}
                sb.addEventListener('updateend',pump);
                sb.addEventListener('error',function(){ if(ms===mine){ fail('MSE 缓冲出错'); recover(); } });
                pump();
              }catch(e){ cannotPlay('MSE 建缓冲失败 '+codec, T.unsupportedCodec+codec); }
            });
            cv.style.display='none'; mv.style.display='block';
          }
          function bufferedEnd(){
            try{ var b=sb.buffered; return b.length?b.end(b.length-1):0; }catch(e){ return 0; }
          }
          // 丢弃旧数据。只在**已知的关键帧边界**切：从 GOP 中间切会把依赖它的后续帧一并删掉（可能删到
          // 正在播的位置）。keep = 缓冲区末尾（最新画面）往前至少保留的秒数——以末尾而不是播放头为基准，
          // 页面在后台暂停时播放头不动，也照样能修剪。
          function trim(keep){
            var limit=bufferedEnd()-keep, cut=-1, i;
            for(i=0;i<keyTimes.length;i++){ if(keyTimes[i]<=limit) cut=i; else break; }
            if(cut<1) return false;
            var start;
            try{ start=sb.buffered.length?sb.buffered.start(0):0; }catch(e){ return false; }
            if(keyTimes[cut]-start<0.5) return false;
            try{ sb.remove(start,keyTimes[cut]); }catch(e){ return false; }
            keyTimes=keyTimes.slice(cut); stats.trims++;
            return true;
          }
          function tryPlay(){
            var p; try{ p=mv.play(); }catch(e){}
            if(p&&p['catch']) p['catch'](function(){});
          }
          function pageHidden(){ return document.hidden===true; }
          function jumpToLive(){
            var b; try{ b=mv.buffered; }catch(e){ return; }
            if(!b.length) return;
            var last=b.length-1;
            try{ mv.currentTime=Math.max(b.start(last),b.end(last)-0.05); }catch(e){}
            mv.playbackRate=1; stats.seeks++;
            // 离上一个关键帧远的话，跳到最新要从那个关键帧一路解过来——画面静着的时候手机很久才出一个关键帧，
            // 一组帧可以有上千帧，解的工夫里又落后了，追不上（真 Chrome 里量过：一组 900 帧时回到前台 8 秒都追
            // 不上）。向手机要一个新的，它到了直接跳到它上面、从它解起（见 pump）。两秒里最多要一次。
            if(sinceKey>120&&Date.now()-wantKey>2000){ wantKey=Date.now(); stats.keysAsked++; wsSend({type:'keyframe'}); }
          }
          // 让播放头贴住最新画面。正常情况下它自己就贴着（服务端给每帧声明的时长不超过它与上一帧的实际间隔、
          // 且不超过 1/60s，媒体时间线从不跑赢实际时间，播放头总是追到末尾等下一帧）；
          // 这里处理三种跑偏：落后一点 → 略加速；落后很多 / 掉到缓冲区之外 → 直接跳；
          // **超前**于缓冲末尾（时钟空转过，如页面曾在后台）→ 拉回来，否则新帧全落在播放头身后、画面冻住。
          function chase(){
            if(pageHidden()) return;  // 后台时视频是暂停的，回到前台再对齐
            var b; try{ b=mv.buffered; }catch(e){ return; }
            if(!b.length) return;
            var last=b.length-1, end=b.end(last), start=b.start(last), lag=end-mv.currentTime;
            if(mv.currentTime<start-0.01||lag>1.5||lag<-0.05) jumpToLive();
            else if(lag>0.4){ if(mv.playbackRate!==1.5) mv.playbackRate=1.5; }
            else if(lag<0.15&&mv.playbackRate!==1){ mv.playbackRate=1; }
            if(mv.paused) tryPlay();
          }
          // 页面进后台：浏览器不再渲染视频，媒体时钟会按实时空转、跑到缓冲末尾之后。所以进后台就暂停时钟
          // （数据照常追加，保持缓冲是最新的）；回到前台跳到最新再播。
          document.addEventListener('visibilitychange',function(){
            if(decoderKind!=='mse'||!sb) return;
            if(pageHidden()){ try{ mv.pause(); }catch(e){} }
            else { jumpToLive(); tryPlay(); }
          });
          function pump(){
            if(!sb||!ms||ms.readyState!=='open'||sb.updating) return;
            // 要来的那个关键帧已经进了缓冲：跳到它上面（往里一毫秒，别落到前一帧上）。页面在后台就不跳，
            // 回到前台时离它很近，照平常的跳法就行。
            if(keyJump>=0){
              var onto=keyJump; keyJump=-1;
              if(!pageHidden()){ try{ mv.currentTime=onto+0.001; }catch(e){} mv.playbackRate=1; stats.keyJumps++; }
            }
            var span=0;
            try{ span=sb.buffered.length?bufferedEnd()-sb.buffered.start(0):0; }catch(e){}
            if(span>20&&trim(8)) return;  // remove 是异步的：做完会再触发 updateend → pump
            if(!queue.length){ chase(); return; }
            var item=queue[0];
            if(item.key) keyTimes.push(bufferedEnd());  // sequence 模式下，这一片就落在当前缓冲区末尾
            try{
              sb.appendBuffer(item.data); queue.shift(); stats.appended++;
              // 要了三秒还没到的不算数了（那时候多半已经自己追上了）。
              if(item.key){ sinceKey=0; if(wantKey&&Date.now()-wantKey<3000) keyJump=keyTimes[keyTimes.length-1]; wantKey=0; }
              else sinceKey++;
              if(mv.videoWidth) gotLive();
            }catch(e){
              if(item.key) keyTimes.pop();
              // 配额满：这一片**没有**追加进去，留在队首，修剪后重试；修剪不动就断开重来。
              if(e&&e.name==='QuotaExceededError'){ if(!trim(1)){ fail('MSE 缓冲已满'); recover(); } }
              else { fail('MSE 追加失败：'+(e&&e.message)); recover(); }
            }
          }
          mv.addEventListener('error',function(){
            if(ms){ fail('视频出错：'+((mv.error&&mv.error.message)||'')); recover(); }
          });
          mv.addEventListener('loadedmetadata',gotLive);
          // 画面多大定下来了、变了（MSE 这一路）：重新摆。
          mv.addEventListener('loadedmetadata',place);
          mv.addEventListener('resize',place);
          setInterval(function(){ if(decoderKind==='mse') pump(); },250);

          // ---- 音频：PCM → WebAudio ----
          // 几路声音（音乐、提示音……）各排各的队：每一路有自己的时间线（audioClocks[路]）。都排在一条线上的话，
          // 同时来的两路会一块接一块串着放，排到半秒以外的被丢掉——两路都断断续续。各排各的，出声时由浏览器混。
          // 每一路还有自己的余量（audioRoom[路]）：放空之后从「现在 + 余量」起排。真手机的媒体声音是一批一批来的
          // （约 0.4 秒一批、一批十几包一起到），下一批晚到得比余量多，这一路就断一下；均匀来的声音（提示音）
          // 用不着多少余量。所以余量从 40 毫秒起，哪一路放空一次就给它加 80 毫秒，加到 320 毫秒为止。
          // 高质量的那一路（线上写 2）从 200 毫秒起：真手机的媒体声音走的是它，成批来，手机自己是按接收端有
          // 1 秒缓冲发的——从 40 毫秒起的话，每次打开页面头一回放歌都要先断一两下才加够。
          // 余量也降得回来，但只在这一路重新起排的那一下降（停了两秒以上又来、换了一条连接），不在连着放的
          // 中间砍声音：离上次动余量过了 15 秒（audioCalm[路]）、刚放完的那一段里离放空最近的一次也还剩
          // 0.1 秒以上（audioSlack[路]），降一档，降到这一路起头的数为止。连着放不停的那一路（音乐）就一直
          // 留着——它不讲究这零点几秒。
          // 换了一条连接之后各路的头一包算重新起排，不算放空：断线重连不是余量不够（audioFresh[路]）。
          // 成批来的那一路还要认出来：60 毫秒之内到了 0.2 秒以上的声音（真手机一批十几包，前后散在二十几
          // 毫秒里；匀速来的那几路 60 毫秒里到不了这么多）。audioBatched[路] 记最近一次成批到的时刻，5 秒
          // 没再见就不算了。它排得远是常态，「排得太远就丢」的那条线要给它放宽。
          var actx=null, audioClocks={}, audioRoom={}, audioBatched={}, audioRun={}, audioBurst={};
          var audioFresh={}, audioCalm={}, audioSlack={};
          var audioBlocked=false, audioPlayed=0, audioSkipped=0, audioGaps=0;
          function audioAhead(){
            var ahead=0, k;
            if(actx) for(k in audioClocks) ahead=Math.max(ahead, audioClocks[k]-actx.currentTime);
            return ahead;
          }
          function batchedLanes(){
            var out={}, k, at=performance.now();
            for(k in audioBatched){ if(at-audioBatched[k]<5000) out[k]=1; }
            return out;
          }
          // 换了一条连接：排出去的声音留着放完（时间线不清，新来的不和它叠），各路的下一包算重新起排。
          function audioRestarts(){ var k; for(k in audioClocks) audioFresh[k]=1; audioRun={}; audioBurst={}; }
          function initAudio(){
            if(actx) return;
            var AC=window.AudioContext||window.webkitAudioContext;
            if(!AC) return;
            try{ actx=new AC(); }catch(e){ actx=null; }
          }
          function playPCM(rate,ch,pcm,lane){
            initAudio(); if(!actx) return;
            // 浏览器要求先有用户手势才出声：没放开前直接丢，不排队（否则一放开会播一大段旧声音）。
            if(actx.state!=='running'){ audioBlocked=true; audioSkipped++; return; }
            audioBlocked=false;
            var frames=Math.floor(pcm.length/(2*ch)); if(frames<1) return;
            var now=actx.currentTime, at=performance.now(), clock=audioClocks[lane]||0;
            var base=lane===2?0.2:0.04, room=audioRoom[lane]||(audioRoom[lane]=base);
            // 重新起排：这一路头一回来、换了连接之后的头一包、停了两秒以上又来（一段提示音放完、暂停了又继续）。
            var fresh=!clock||audioFresh[lane]||now-clock>=2; audioFresh[lane]=0;
            if(!clock) audioCalm[lane]=now;
            // 到达的时刻用 performance.now()：声音时钟一格几毫秒到几十毫秒（各浏览器不一样），分不清前后脚。
            if(at-(audioBurst[lane]||-1e9)>60){ audioBurst[lane]=at; audioRun[lane]=0; }
            audioRun[lane]+=frames/rate;
            if(audioRun[lane]>0.2) audioBatched[lane]=at;
            if(clock<now+0.01){
              if(!fresh){
                // 连着放的中间放空了：余量不够，加一档。
                audioGaps++; room=Math.min(0.32,room+0.08); audioRoom[lane]=room; audioCalm[lane]=now;
              } else if(room>base&&now-(audioCalm[lane]||0)>=15&&(audioSlack[lane]===undefined||audioSlack[lane]>=0.1)){
                // 重新起排，余量很久没动过，刚放完的那一段也没有离放空近过：降一档（不低于这一路起头的数）。
                room=Math.max(base,room-0.08); audioRoom[lane]=room; audioCalm[lane]=now;
              }
              delete audioSlack[lane];
              clock=now+room;
            } else if(fresh&&clock<now+room){
              // 换了连接、连得快：前一条连接排下的还没放完，可剩的不够一档余量。接着它排的话余量就只剩那一点，
              // 下一次晚到就放空——补足到一档（中间多出一小段静音；换连接本来就丢了一截声音）。
              clock=now+room;
            } else if(audioSlack[lane]===undefined||clock-now<audioSlack[lane]) audioSlack[lane]=clock-now;
            // 排得太远了就丢掉这一包追平延迟：均匀来的那几路是「余量 + 半秒」；成批来的一批就有 0.4 秒，
            // 早到晚到又差着一截，再放宽四分之一秒，不然每批的尾巴都会被丢。
            if(clock-now>room+(at-(audioBatched[lane]||-1e9)<5000?0.75:0.5)){ audioSkipped++; return; }
            var buf=actx.createBuffer(ch,frames,rate), c, i, o, s, off;
            for(c=0;c<ch;c++){
              o=buf.getChannelData(c);
              for(i=0;i<frames;i++){ off=(i*ch+c)*2; s=pcm[off]|(pcm[off+1]<<8); o[i]=(s>=32768?s-65536:s)/32768; }
            }
            var src=actx.createBufferSource(); src.buffer=buf; src.connect(actx.destination);
            src.start(clock); audioClocks[lane]=clock+buf.duration; audioPlayed++;
          }
          // 任何一次触摸/点击都顺便放开声音与（老 WebView 上需要手势的）视频播放。
          function unlock(){
            initAudio();
            if(actx&&actx.state!=='running'){ try{ actx.resume(); }catch(e){} }
            if(decoderKind==='mse'&&mv.paused) tryPlay();
          }
          // 这个按钮在 #stage 之外：点它只放开声音，不会当成触摸发给手机。
          snd.addEventListener('click',function(){ unlock(); audioBlocked=false; render(); });

          // ---- 收消息 ----
          function onBinary(ab){
            var u=new Uint8Array(ab), op=u[0], dv;
            if(op===1||op===2){
              if(decoderKind!=='webcodecs'||u.length<10) return;
              dv=new DataView(ab); stats.framesIn++; arrived();
              decodeVideo(u.subarray(9), op===1, dv.getUint32(1)*4294967296+dv.getUint32(5));
            } else if(op===3){
              if(u.length<17) return;
              dv=new DataView(ab); playPCM(dv.getUint32(9), u[13], u.subarray(15), u[14]);
            } else if(op===4){
              if(decoderKind!=='mse') return;
              queue.push({data:u.subarray(1), key:false}); pump();
            } else if(op===5||op===6){
              if(decoderKind!=='mse'||u.length<10) return;
              stats.framesIn++; arrived();
              queue.push({data:u.subarray(9), key:op===5});
              if(queue.length>600){ fail('MSE 追加积压'); recover(); return; }
              pump();
            }
          }
          function onText(t){
            var m; try{ m=JSON.parse(t); }catch(e){ return; }
            if(m.type==='hello'){
              // 手机上的 App 更新过、这一页还是旧的：重新载入一次拿新的。同一版只试一次（记在这个标签页的
              // 会话存储里；存不了就不试）——载入回来要是还对不上，照旧用着，不没完没了地转。
              if(m.page&&m.page!==PAGE&&staleFor(m.page)){ status('手机上的版本更新了，正在重新载入…'); location.reload(); return; }
              endCode=''; status('已连接，等待画面…'); render();
            }
            else if(m.type==='format'){
              fmt=m; notice=''; noticeCode=''; render();
              if(m.decoder==='mse'){
                // codec 没变就沿用现有缓冲（新的 init 段直接追加）；变了（换档次）才重建。
                if(decoderKind==='mse'&&(!ms||m.codec!==mseCodec)) setupMSE(m.codec);
              } else { closeDecoder(); }
            }
            else if(m.type==='pong'){ clockOffset=m.s-(m.t0+performance.now()*1000)/2; }
            else if(m.type==='notice'){ notice=m.text||''; noticeCode=m.code||''; status(notice); render(); }
            else if(m.type==='end'){
              saidEnd=true;
              if(m.code==='resizing'){
                // 这一次投屏还在（castVideo 不动），马上会重来：重连试得紧一些。
                resizeOver(); resizing=true; liveVideo=false; quickRetries=3; fastRetry=true;
                resizeTimer=setTimeout(function(){
                  resizeTimer=0; if(!resizing) return;
                  resizing=false;
                  // 连都没连回来：照「已停止」说（下一次连上会清掉）。连回来了只是画面还没到：照平常的说。
                  if(!(ws&&ws.readyState===1)){ endCode='stopped'; castVideo=false; }
                  render();
                },10000);
                status('画面换尺寸，等它重来'); render();
              } else {
                resizeOver();
                endCode=(m.code==='not-started'&&!castVideo)?'not-started':'stopped';
                castVideo=false; liveVideo=false; status('投屏收场：'+endCode); render();
              }
            }
          }

          // ---- 触控：归一化到**画面内容**（去掉 object-fit 的黑边），多指 ----
          function contentRect(){
            if(!haveVideo) return null;
            var mse=decoderKind==='mse', el=mse?mv:cv, r=el.getBoundingClientRect();
            var w=mse?mv.videoWidth:cv.width, h=mse?mv.videoHeight:cv.height;
            if(!w||!h||!r.width||!r.height) return null;
            var scale=Math.min(r.width/w,r.height/h), cw=w*scale, ch=h*scale;
            return {l:r.left+(r.width-cw)/2, t:r.top+(r.height-ch)/2, w:cw, h:ch};
          }
          function clamp01(x){ return x<0?0:(x>1?1:x); }
          var touches={};
          function wsSend(o){ try{ if(ws&&ws.readyState===1) ws.send(JSON.stringify(o)); }catch(e){} }
          function sendTouches(){
            var pts=[], k;
            for(k in touches){ if(Object.prototype.hasOwnProperty.call(touches,k)) pts.push(touches[k]); }
            wsSend({type:'touches',points:pts});
          }
          // 按下点落在黑边上不算触摸；已按下的手指滑出画面则贴边。
          function down(id,x,y){
            unlock();
            // 真手指（鼠标键也算）按下：滚轮合成的那一下当场收掉，不和它叠在一起。
            if(id!==-1&&id!==-2) wheelEnd();
            var c=contentRect(); if(!c) return false;
            var nx=(x-c.l)/c.w, ny=(y-c.t)/c.h;
            if(nx<0||nx>1||ny<0||ny>1) return false;
            touches[id]={id:id,x:nx,y:ny}; sendTouches(); return true;
          }
          function move(id,x,y){
            if(!touches[id]) return;
            var c=contentRect(); if(!c) return;
            touches[id]={id:id,x:clamp01((x-c.l)/c.w),y:clamp01((y-c.t)/c.h)}; sendTouches();
          }
          function up(id){ if(touches[id]){ delete touches[id]; sendTouches(); } }
          function releaseAll(){
            wheelEnd();
            var any=false, k; for(k in touches){ any=true; } touches={}; if(any) sendTouches();
          }
          if(window.PointerEvent){
            stage.addEventListener('pointerdown',function(e){
              if(e.pointerType==='mouse'&&e.button!==0) return;
              if(down(e.pointerId,e.clientX,e.clientY)){ try{ stage.setPointerCapture(e.pointerId); }catch(x){} }
              e.preventDefault();
            });
            stage.addEventListener('pointermove',function(e){ move(e.pointerId,e.clientX,e.clientY); });
            stage.addEventListener('pointerup',function(e){ up(e.pointerId); });
            stage.addEventListener('pointercancel',function(e){ up(e.pointerId); });
          } else {
            var eachTouch=function(e,fn){
              for(var i=0;i<e.changedTouches.length;i++){
                var t=e.changedTouches[i]; fn(t.identifier,t.clientX,t.clientY);
              }
              e.preventDefault();
            };
            stage.addEventListener('touchstart',function(e){ eachTouch(e,down); });
            stage.addEventListener('touchmove',function(e){ eachTouch(e,move); });
            stage.addEventListener('touchend',function(e){ eachTouch(e,up); });
            stage.addEventListener('touchcancel',function(e){ eachTouch(e,up); });
            stage.addEventListener('mousedown',function(e){ if(e.button===0) down('m',e.clientX,e.clientY); });
            window.addEventListener('mousemove',function(e){ move('m',e.clientX,e.clientY); });
            window.addEventListener('mouseup',function(){ up('m'); });
          }
          stage.addEventListener('contextmenu',function(e){ e.preventDefault(); });
          window.addEventListener('blur',releaseAll);

          // ---- 滚轮和触控板：没有触摸屏的电脑上，拿它们合成手指 ----
          // 触控板两指捏合（浏览器报成带 Ctrl 的滚轮）、按着 Ctrl 滚滚轮：两根手指以光标为中心张开或并拢（缩放）。
          // 滚轮、触控板两指滑动：一根手指从光标处拖（滚动、翻页）。停 160 毫秒算这一下做完，手指抬起。
          // 合成的手指用 -1、-2 当编号：真指针的编号不是负数，撞不上。真手指按着的时候不合成。
          //
          // 规矩：合成的手指按下之后一定先动过一段才抬起——按下就抬、按下没怎么动就抬，手机上是一次点击，
          // 点中的是光标底下的按钮。所以滚的量先攒着，攒够手机不会当成点击的一段才按下，按下的同时把攒的走完；
          // 按下的地方给这一段留足余地（贴着边的地方往里让）；走到头先停在头上，下一格再抬起、重新起手。
          var wheel={kind:'',timer:0,cx:0,cy:0,half:0,x:0,y:0,scale:1,ax:0,ay:0,af:1};
          function wheelEnd(){
            if(wheel.timer){ clearTimeout(wheel.timer); wheel.timer=0; }
            wheel.ax=0; wheel.ay=0; wheel.af=1;
            if(!wheel.kind) return;
            wheel.kind=''; up(-1); up(-2);
          }
          function wheelRest(){ if(wheel.timer) clearTimeout(wheel.timer); wheel.timer=setTimeout(wheelEnd,160); }
          function realFingerDown(){
            var k; for(k in touches){ if(k!=='-1'&&k!=='-2') return true; }
            return false;
          }
          function within(v,most){ return v<-most?-most:(v>most?most:v); }
          function onPicture(c,x,y){ return x>=c.l&&x<=c.l+c.w&&y>=c.t&&y<=c.t+c.h; }
          // 合成的手指够得到的范围：画面四边各往里收 2%，不贴着边。
          function reach(c){ return {l:c.l+c.w*0.02,r:c.l+c.w*0.98,t:c.t+c.h*0.02,b:c.t+c.h*0.98}; }
          // 攒够三成的缩放（一格鼠标滚轮就够）才按下。张开从相隔两成宽起手，并拢从相隔六成宽起手；中心离左右两边
          // 至少留三成宽，两根手指最远张到那儿、最近并到相隔一成二。到头了下一格抬起，重新起手。
          function pinchBy(factor,x,y){
            // 量是零的（带 Ctrl 横着滚）什么都不做：不然缩放当中会被当成「到头了」抬起来。
            var c=contentRect(); if(!c||!(factor>0)||factor===1) return;
            var most=c.w*0.3, least=c.w*0.06, to;
            if(wheel.kind==='pinch'){
              to=Math.min(Math.max(wheel.half*factor,least),most);
              if(to!==wheel.half){
                wheel.half=to; move(-1,wheel.cx-to,wheel.cy); move(-2,wheel.cx+to,wheel.cy);
                wheelRest(); return;
              }
            }
            if(wheel.kind) wheelEnd();
            if(!onPicture(c,x,y)) return;
            wheel.ax=0; wheel.ay=0; wheel.af*=factor; wheelRest();
            if(wheel.af<1.3&&wheel.af*1.3>1) return;
            var r=reach(c), from=wheel.af>1?c.w*0.1:most;
            to=Math.min(Math.max(from*wheel.af,least),most);
            wheel.half=to;
            wheel.cx=Math.min(Math.max(x,r.l+most),r.r-most); wheel.cy=Math.min(Math.max(y,r.t),r.b);
            down(-1,wheel.cx-from,wheel.cy); down(-2,wheel.cx+from,wheel.cy);
            wheel.kind='pinch';
            move(-1,wheel.cx-to,wheel.cy); move(-2,wheel.cx+to,wheel.cy);
          }
          // 一指照滚的方向反着拖（往下滚 = 内容往上走）。攒够画面短边的 5% 才按下；按下的地方是光标处，光标贴着
          // 边、又是朝边上拖的时候往里让，让到攒的这一段走得完。再走就出了范围：下一格抬起，重新起手。
          function dragBy(dx,dy,x,y){
            var c=contentRect(); if(!c) return;
            var r=reach(c), nx, ny;
            if(wheel.kind==='drag'){
              nx=wheel.x-dx; ny=wheel.y-dy;
              if(nx>=r.l&&nx<=r.r&&ny>=r.t&&ny<=r.b){
                wheel.x=nx; wheel.y=ny; move(-1,nx,ny);
                wheelRest(); return;
              }
            }
            if(wheel.kind) wheelEnd();
            if(!onPicture(c,x,y)) return;
            wheel.af=1; wheel.ax+=dx; wheel.ay+=dy; wheelRest();
            var least=Math.min(c.w,c.h)*0.05;
            if(Math.abs(wheel.ax)<least&&Math.abs(wheel.ay)<least) return;
            var ax=within(wheel.ax,(r.r-r.l)*0.9), ay=within(wheel.ay,(r.b-r.t)*0.9);
            var sx=Math.min(Math.max(x,r.l+Math.max(ax,0)),r.r+Math.min(ax,0));
            var sy=Math.min(Math.max(y,r.t+Math.max(ay,0)),r.b+Math.min(ay,0));
            wheel.x=sx-ax; wheel.y=sy-ay;
            down(-1,sx,sy);
            wheel.kind='drag';
            move(-1,wheel.x,wheel.y);
          }
          stage.addEventListener('wheel',function(e){
            e.preventDefault();
            if(realFingerDown()) return;
            var unit=e.deltaMode===1?16:(e.deltaMode===2?window.innerHeight:1);
            // 鼠标滚轮一格是一百上下，触控板一下只有几：夹一夹，一格滚轮最多缩放三成多、拖一百来个像素。
            if(e.ctrlKey) pinchBy(Math.exp(-within(e.deltaY*unit,40)*0.008),e.clientX,e.clientY);
            else dragBy(within(e.deltaX*unit,120),within(e.deltaY*unit,120),e.clientX,e.clientY);
          },{passive:false});
          // Safari 的触控板捏合不报滚轮，报这一组；scale 是相对起手那一刻的倍数。手指什么时候抬起照旧看停没停。
          stage.addEventListener('gesturestart',function(e){ e.preventDefault(); wheel.scale=1; });
          stage.addEventListener('gesturechange',function(e){
            e.preventDefault();
            if(realFingerDown()) return;
            var s=e.scale>0?e.scale:1;
            pinchBy(s/wheel.scale,e.clientX,e.clientY); wheel.scale=s;
          });
          stage.addEventListener('gestureend',function(e){ e.preventDefault(); });

          // ---- 连接：断线抖动重连 ----
          // 解码出错之类：这条连接不要了，另连一条、从新的关键帧起。好好放了一阵（5 秒以上）才出的错马上重连；
          // 一连上就出错、接连出错的（这块屏解不了这路画面、解码器一直起不来）一次比一次等得久：0.3、1、3 秒，
          // 之后每 8 秒一次。它每重连一回，手机那头都要重新给它一遍画面、多半还要向手机要一个关键帧（手机为此
          // 重建编码器，所有观众的画面跟着糊一下）：一秒连两三回的话，别的观众就一直是糊的，它自己也白转。
          var strikes=0, recoverWait=0;
          function recover(){
            var s=ws;
            if(s&&lasted(s)) strikes=0; else if(strikes<4) strikes++;
            recoverWait=[300,300,1000,3000,8000][strikes];
            stats.recovers++; fastRetry=true;
            if(s){ try{ s.close(); }catch(e){} }
          }
          // 这条连接不要了，马上另起一条——不等它自己走完关闭的那几步。对面已经不在了的连接（手机掉过一次网、
          // 手机上的 App 重开过），浏览器这头看着还「连着」，发什么都没有回音；等它自己发现要几十秒，
          // 走正常的关闭也要等对面回话，同样等不到。所以直接把它撇开：它之后再有什么动静都不理。
          function abandon(){
            var s=ws; if(!s) return;
            ws=null; touches={}; liveVideo=false; if(!lostAt) lostAt=Date.now();
            stats.abandoned++; unanswered=0;
            status('已断开，重连中…'); render();
            try{ s.close(); }catch(e){}
            if(lasted(s)) quickRetries=3;
            fastRetry=true; scheduleRetry();
          }
          // 这条连接算不算「好好连着过」：对面有过回音，而且从头一次有回音算起过了 5 秒以上。刚连上就掉的不算——
          // 连上就被对面掐掉的观众（比如总是跟不上）不该因此连得更勤。
          function lasted(s){ return !!s.heardAt&&Date.now()-s.heardAt>=5000; }
          function scheduleRetry(){
            if(retryTimer) return;
            // 平时每 1.5 秒试一次。好好连着的连接掉了，头三次试得紧（0.3 / 0.5 / 0.7 秒）：对面多半马上就回来
            // （手机的 Wi‑Fi 闪了一下、手机上停了又开），不让观众白等一秒多；三次都没连上就回到 1.5 秒，一连上
            // 这个数就清掉。解码出错后的重连也用短延迟，尽快拿到新关键帧——接连出错的除外，见 recover。
            // ±20% 抖动，避免多观众同步重连。
            var base=1500;
            if(quickRetries>0){ base=[700,500,300][quickRetries-1]; quickRetries--; }
            if(fastRetry){ base=recoverWait||300; recoverWait=0; }
            var delay=base+base*0.2*(Math.random()*2-1);
            fastRetry=false;
            retryTimer=setTimeout(function(){ retryTimer=0; connect(); },delay);
          }
          // 这一版（手机报来的）还没为它重新载入过：记下来并答 true；已经试过、或者记不下来，答 false。
          function staleFor(version){
            try{
              if(sessionStorage.getItem('castlink.reloadedFor')===version) return false;
              sessionStorage.setItem('castlink.reloadedFor',version);
              return sessionStorage.getItem('castlink.reloadedFor')===version;
            }catch(e){ return false; }
          }
          function connect(){
            var sock;
            try{ sock=new WebSocket((location.protocol==='https:'?'wss':'ws')+'://'+location.host+'/stream'); }
            catch(e){ scheduleRetry(); return; }
            ws=sock; sock.binaryType='arraybuffer'; connectStarted=Date.now(); unanswered=0;
            sock.onopen=function(){
              if(ws!==sock) return;
              unanswered=0;
              stats.connects++; status('握手…'); liveVideo=false; lostAt=0; saidEnd=false; render();
              reportBase={framesIn:stats.framesIn, shown:shown(), audio:audioPlayed, errors:errorsTold, fit:fitFrames};
              lastArrival=0;
              // 每条连接都是一次全新的会话：解码器、MSE 缓冲全部重来；各路声音从头起排。
              closeDecoder(); resetMSE(); audioRestarts(); fmt=null; notice=''; noticeCode='';
              wsSend({type:'ready',decoder:decoderKind,viewer:viewer,h265:h265ok,audioClock:true,follow:follows,
                viewW:window.innerWidth||0, viewH:window.innerHeight||0, dpr:window.devicePixelRatio||1});
            };
            sock.onmessage=function(ev){
              if(ws!==sock) return;
              unanswered=0;
              if(!sock.heardAt){ sock.heardAt=Date.now(); quickRetries=0; }
              if(typeof ev.data==='string') onText(ev.data); else onBinary(ev.data);
            };
            sock.onclose=function(){
              if(ws!==sock) return;
              ws=null; touches={}; liveVideo=false; if(!lostAt) lostAt=Date.now();
              if(lasted(sock)) quickRetries=3;
              status('已断开，重连中…'); render(); scheduleRetry();
            };
            sock.onerror=function(){ try{ sock.close(); }catch(e){} };
          }
          // 每秒问候一句（手机每句都回，一来一回各几十个字节），顺带看这条连接还活着没有：
          // - 连着的：连问三句、中间对面一个字都没来过（画面、回话都算），就当它已经死了，撇开重连——对面没了之后
          //   3 到 4 秒发现。按「问了几句没回音」数，不按钟点数——页面在后台时定时器会被浏览器拖慢到一分钟一次，
          //   按钟点算会把好好的连接判死。
          // - 还在连的：5 秒没连上就撇开重来。对面不在的时候浏览器自己要重试很久才放弃，其间对面回来了它也
          //   不知道，重来一次反而马上就连上。
          setInterval(function(){
            if(!ws) return;
            if(ws.readyState===1){
              if(unanswered>=3){ abandon(); return; }
              unanswered++;
              wsSend({type:'ping',t0:performance.now()*1000});
            } else if(ws.readyState===0&&Date.now()-connectStarted>5000){ abandon(); }
          },1000);

          // ---- 状态栏与诊断 ----
          // MSE 下「上屏了多少帧」：取 requestVideoFrameCallback 元数据里的 presentedFrames（送去合成的帧数）。
          // - 不能数回调次数：60fps 时回调会漏（实测每秒只触发 45~51 次，而像素核对是 60 帧全部上屏）。
          // - 不能用 totalVideoFrames - droppedVideoFrames：本页是「来一帧显示一帧」，每帧都晚于自己名义上的
          //   时间戳才到，浏览器把它们全记成 dropped（迟到），但其实都画出来了。
          var presentedBase=0, presentedLast=0;
          if(mv.requestVideoFrameCallback){
            var onPresented=function(now,meta){
              var n=(meta&&meta.presentedFrames)||0;
              if(n<presentedLast) presentedBase+=presentedLast;  // 重连后视频元素重置，计数从头来
              presentedLast=n;
              mv.requestVideoFrameCallback(onPresented);
            };
            mv.requestVideoFrameCallback(onPresented);
          }
          // 没有 requestVideoFrameCallback 的老浏览器读的那两个数，视频元素一重置（每次重连、换编码）就从头数。
          // 对外同样只增不减：读到它变小了，就把之前那一段垫在底下。至少每秒读一次（状态栏那个定时器），漏不掉。
          var polledBase=0, polledLast=0;
          function mseFrames(){
            if(mv.requestVideoFrameCallback) return presentedBase+presentedLast;
            var n=polledLast;
            try{
              if(mv.getVideoPlaybackQuality) n=mv.getVideoPlaybackQuality().totalVideoFrames;
              else n=mv.webkitDecodedFrameCount||0;  // 更老的只有「解码了多少帧」
            }catch(e){}
            if(n<polledLast) polledBase+=polledLast;
            polledLast=n;
            return polledBase+polledLast;
          }
          function shown(){ return decoderKind==='mse'?mseFrames():stats.framesShown; }
          var lastShown=0, lastTick=performance.now();
          setInterval(function(){
            render();
            var now=performance.now(), n=shown(), fps=Math.round((n-lastShown)*1000/(now-lastTick));
            lastShown=n; lastTick=now;
            if(!ws||ws.readyState!==1||notice||!haveVideo) return;
            var w=decoderKind==='mse'?mv.videoWidth:cv.width, h=decoderKind==='mse'?mv.videoHeight:cv.height;
            status('CastLink '+w+'x'+h+' '+fps+'fps '+(decoderKind==='mse'?'MSE':'WebCodecs')
              +(audioBlocked?' · 点一下屏幕开启声音':''));
          },1000);
          // 每 2 秒向手机自报一次播放情况：车机浏览器接不了调试器，手机这头靠它知道对面有没有在放。
          // 连同窗口此刻的大小（CSS 像素）和设备像素比：手机据此知道画面编多大才不浪费。
          function report(){
            if(!ws||ws.readyState!==1) return;
            // 都从这条连接算起（见 reportBase）。显示的不会比收到的多：上一条连接的最后一幅晚一步才上屏的，不算。
            var mse=decoderKind==='mse', n=errorsTotal-reportBase.errors, got=stats.framesIn-reportBase.framesIn;
            wsSend({type:'report', viewer:viewer, decoder:decoderKind, secure:!!window.isSecureContext,
              visible:document.visibilityState!=='hidden',
              codec:haveVideo?(mse?mseCodec:wcCodec):'',
              width:mse?mv.videoWidth:cv.width, height:mse?mv.videoHeight:cv.height,
              framesIn:got, framesShown:Math.max(0,Math.min(shown()-reportBase.shown,got)),
              framesFit:Math.max(0,Math.min(Math.round(fitFrames-reportBase.fit),got)),
              audio:actx?actx.state:'none', audioPlayed:audioPlayed-reportBase.audio,
              errors:n, lastError:n?String(stats.errors[stats.errors.length-1]):'',
              status:String(st.textContent||''),
              viewW:window.innerWidth||0, viewH:window.innerHeight||0, dpr:window.devicePixelRatio||1});
            errorsTold=errorsTotal;
          }
          setInterval(report,2000);
          // 窗口变了（拉动分屏、横竖屏切换）：画面马上重新摆；等它停下来 0.3 秒就报，不等下一个 2 秒。
          var viewReportTimer=0;
          function viewChanged(){
            place();
            if(viewReportTimer) clearTimeout(viewReportTimer);
            viewReportTimer=setTimeout(function(){ viewReportTimer=0; report(); },300);
          }
          window.addEventListener('resize',viewChanged);
          // 设备像素比变了而窗口的 CSS 大小没变（窗口拖到另一块密度不一样的屏上）：没有 resize 事件，另外盯着。
          // 媒体查询只能问「是不是正好这个比值」，所以每变一次换一条新的来盯。
          function watchPixelRatio(){
            if(!window.matchMedia) return;
            var query=window.matchMedia('(resolution: '+(window.devicePixelRatio||1)+'dppx)');
            var changed=function(){
              if(query.removeEventListener) query.removeEventListener('change',changed); else query.removeListener(changed);
              viewChanged(); watchPixelRatio();
            };
            if(query.addEventListener) query.addEventListener('change',changed); else if(query.addListener) query.addListener(changed);
          }
          watchPixelRatio();
          // 有的环境里那个事件不来（自动化里只改设备像素比的时候就不来）：每秒再看一眼，没变就什么都不做。
          setInterval(place,1000);
          // 控制台/自动化测试用：window.__castlink.stats()；hvcCodec 是给自动化直接叫的（能解 H.265 的浏览器少，
          // 那条路整条跑不起来的机器上也要验得到这个串算得对，见 Tools/browser-e2e 的 hvc-codec-string）；
          // recover 也是给自动化叫的（摆「解码接连出错」，见 decode-error-backoff）。
          window.__castlink={hvcCodec:hvcCodec, recover:recover, fail:fail, stats:function(){
            var b=[], i, lag=0;
            try{ for(i=0;i<mv.buffered.length;i++) b.push([mv.buffered.start(i),mv.buffered.end(i)]); }catch(e){}
            if(b.length) lag=b[b.length-1][1]-mv.currentTime;
            return {page:PAGE, size:sizeMode, placed:placed, decoder:decoderKind, secure:!!window.isSecureContext,
              canWebCodecs:canWC, canMSE:canMSE,
              ws:ws?ws.readyState:-1, connects:stats.connects, abandoned:stats.abandoned, recovers:stats.recovers,
              strikes:strikes, format:fmt, haveVideo:haveVideo,
              width:decoderKind==='mse'?mv.videoWidth:cv.width, height:decoderKind==='mse'?mv.videoHeight:cv.height,
              framesIn:stats.framesIn, framesShown:shown(), fit:Math.round(fitFrames), appended:stats.appended, queue:queue.length,
              buffered:b, currentTime:mv.currentTime, lag:lag, playbackRate:mv.playbackRate, paused:mv.paused,
              seeks:stats.seeks, trims:stats.trims, keyTimes:keyTimes.length,
              sinceKey:sinceKey, keysAsked:stats.keysAsked, keyJumps:stats.keyJumps,
              lastKey:keyTimes.length?keyTimes[keyTimes.length-1]:-1,
              decodeQueue:dec?dec.decodeQueueSize:0, audio:actx?actx.state:'none', audioPlayed:audioPlayed,
              audioSkipped:audioSkipped, audioAhead:audioAhead(), audioGaps:audioGaps, audioRoom:audioRoom,
              audioBatched:batchedLanes(), clockOffset:clockOffset,
              touches:touches, content:contentRect(), errors:stats.errors.slice(), status:st.textContent,
              end:endCode, resizing:resizing, follows:follows, card:cardEl.style.display==='none'?'':String(titleEl.textContent||'')};
          }};

          // ---- 启动 ----
          function boot(){
            if(decoderKind==='none'){ unsupported=true; fail('此浏览器既没有 WebCodecs 也没有 MSE(H.264)，无法播放'); render(); return; }
            render();
            // MSE 能不能播 H.265 取决于浏览器与硬件：问一下，随 ready 告诉手机（按 1080p60 Level 4.1 探测，对齐 WebCodecs）。
            var mseH265=function(){
              try{ return !!(MS&&MS.isTypeSupported('video/mp4; codecs="hvc1.1.6.L123.B0"')); }catch(e){ return false; }
            };
            if(decoderKind!=='webcodecs'){ h265ok=mseH265(); connect(); return; }
            // 有 WebCodecs 不等于能解 H.264：探测一下，不行就退到 MSE；顺便探测 H.265。
            var probe=function(codec){
              try{ return VideoDecoder.isConfigSupported({codec:codec}).then(
                function(r){ return !!(r&&r.supported); }, function(){ return false; }); }
              catch(e){ return Promise.resolve(false); }
            };
            probe('avc1.42E01F').then(function(ok){
              if(!ok&&canMSE&&!forced) decoderKind='mse';
              return decoderKind==='webcodecs'?probe('hvc1.1.6.L123.B0'):false;
            }).then(function(ok){ h265ok=decoderKind==='mse'?mseH265():ok; connect(); });
          }
          boot();
        })();
        </script></body></html>
        """
}
