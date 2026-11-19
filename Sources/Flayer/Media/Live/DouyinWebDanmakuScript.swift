import Foundation

/// Original local instrumentation. It observes the first-party page's own
/// WebSockets; it does not implement, copy or export platform signing code.
enum DouyinWebDanmakuScript {
    // l10n-ignore
    static let source = #"""
    (() => {
      'use strict';
      const channel = window.webkit.messageHandlers.flayerDanmaku;
      const sockets = new Set(), workers = new Set(), sharedPorts = new Set();
      let disposed = false, pending = 0, blocked = 0, socketCount = 0, workerCount = 0, sharedWorkerCount = 0, scriptErrors = 0, policyErrors = 0, lastErrorType = "none";
      window.addEventListener('error', e => { scriptErrors++; const name = e.error && e.error.name; lastErrorType = ['TypeError','ReferenceError','SyntaxError','SecurityError','NotAllowedError','AbortError'].includes(name) ? name:'other'; });
      document.addEventListener('securitypolicyviolation', () => { policyErrors++; });
      for (const key of ['Worker','SharedWorker']) {
        const Constructor = window[key];
        if (Constructor) window[key] = new Proxy(Constructor, { construct(target,args) {
          if (key === 'Worker') workerCount++; else sharedWorkerCount++;
          const instance = Reflect.construct(target,args);
          if (key === 'Worker') workers.add(instance); else if (instance.port) sharedPorts.add(instance.port);
          return instance;
        }});
      }
      Object.defineProperty(window, '__flayerDanmakuInspect', { configurable:false, value: () => {
        const title = document.title || '', text = (document.body && document.body.innerText || '').slice(0,20000);
        return {ready:document.readyState, sockets:socketCount, workers:workerCount, sharedWorkers:sharedWorkerCount, scriptErrors,
          challenge:/验证码|安全验证|访问验证|captcha|verify/i.test(title) || (text.length < 10000 && /请完成验证|拖动滑块|验证后继续访问/.test(text)),
          login:/登录|login/i.test(title) && text.length < 10000,
          region:/本区域未开放|所在地区.*不可用|当前地区.*不可用|地区限制|区域限制/.test(text), hidden:document.hidden, scripts:document.scripts.length, bodyLength:text.length, policyErrors, lastErrorType, offline:/直播已结束|主播暂未开播|主播已下播|直播已关播/.test(text)};
      }});
      const post = x => { if (!disposed) channel.postMessage(x); };
      const deny = () => Promise.reject(new DOMException('Unavailable in Flayer danmaku session', 'NotAllowedError'));
      const media = HTMLMediaElement.prototype;
      Object.defineProperty(media, 'play', { value: function() { blocked++; this.muted = true; this.pause(); return deny(); }, configurable: false });
      const mute = element => { element.muted = true; element.autoplay = false; element.pause(); };
      document.addEventListener('play', e => { if (e.target instanceof HTMLMediaElement) mute(e.target); }, true);
      new MutationObserver(() => document.querySelectorAll('video,audio').forEach(mute)).observe(document, { childList: true, subtree: true });
      for (const key of ['AudioContext','webkitAudioContext','RTCPeerConnection','webkitRTCPeerConnection']) {
        try { Object.defineProperty(window, key, { value: function() { throw new DOMException('Unavailable', 'NotAllowedError'); }, configurable: false }); } catch (_) {}
      }
      try { navigator.mediaDevices.getUserMedia = deny; navigator.mediaDevices.getDisplayMedia = deny; } catch (_) {}
      try { navigator.getUserMedia = (_a,_b,failure) => failure && failure(new DOMException('Unavailable','NotAllowedError')); } catch (_) {}
      const Original = window.WebSocket;
      window.WebSocket = new Proxy(Original, { construct(target, args) {
        socketCount++;
        const socket = Reflect.construct(target, args);
        // Shutdown owns every page-created socket, including non-chat sockets.
        sockets.add(socket);
        socket.addEventListener('close', () => sockets.delete(socket), {once:true});
        let observed = false;
        try { const u = new URL(String(args[0]), location.href); observed = u.protocol === 'wss:' && (u.hostname === 'douyin.com' || u.hostname.endsWith('.douyin.com')) && u.pathname.includes('/webcast/im/push'); } catch (_) {}
        if (!observed) return socket;
        socket.addEventListener('open', () => post({kind:'open'}));
        socket.addEventListener('close', () => post({kind:'socketClosed'}));
        socket.addEventListener('message', async e => {
          if (disposed || pending >= 8) return;
          pending++;
          try {
            let bytes;
            if (e.data instanceof ArrayBuffer) bytes = new Uint8Array(e.data);
            else if (e.data instanceof Blob && e.data.size <= 4194304) bytes = new Uint8Array(await e.data.arrayBuffer());
            else return;
            if (disposed || bytes.length > 4194304) return;
            let value = '';
            for (let i = 0; i < bytes.length; i += 16384) value += String.fromCharCode.apply(null, bytes.subarray(i, i + 16384));
            post({kind:'frame', data:btoa(value)});
          } finally { pending--; }
        });
        return socket;
      }});
      Object.defineProperty(window, '__flayerDanmakuClose', { configurable:false, value: async () => {
        disposed = true;
        const current = Array.from(sockets);
        for (const worker of workers) { try { worker.terminate(); } catch (_) {} }
        for (const port of sharedPorts) { try { port.close(); } catch (_) {} }
        workers.clear(); sharedPorts.clear();
        await Promise.all(current.map(socket => new Promise(resolve => {
          if (socket.readyState === Original.CLOSED) { resolve(); return; }
          const timer = setTimeout(resolve, 1000);
          socket.addEventListener('close', () => { clearTimeout(timer); resolve(); }, {once:true});
          try { socket.close(1000); } catch (_) { resolve(); }
        })));
        return { remaining:Array.from(sockets).filter(s => s.readyState !== Original.CLOSED).length, blockedMedia:blocked };
      }});
      post({kind:'installed'});
    })();
    """#
    static let mediaRules:String = {
        var rules:[[String:Any]] = [["trigger":["url-filter":".*","resource-type":["media"]],"action":["type":"block"]]]
        // WebKit's content-rule regex compiler does not support disjunctions.
        for ext in ["m3u8","flv","mpd","ts","m4s","mp4","aac"] {
            for suffix in ["[?/#]","$"] {
                rules.append(["trigger":["url-filter":"\\." + ext + suffix],"action":["type":"block"]])
            }
        }
        return String(decoding:try! JSONSerialization.data(withJSONObject:rules),as:UTF8.self)
    }()
}
