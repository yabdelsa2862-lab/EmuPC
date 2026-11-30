// SPDX-License-Identifier: GPL-3.0-or-later
// Madeira Converter Exception: see LICENSE-EXCEPTION.md

import Foundation

// EmuPC second screen: another phone on the same Wi-Fi as a trackpad and a
// panel of hotkeys, for a game playing on this device (or on a TV through it).
// The Wi-Fi controllers server serves it at /keys?t=<code> beside the gamepad
// page; it joins over the same WebSocket with "code|name|id|keys" and takes no
// controller slot. Messages are text:
//   m dx dy      move the mouse (relative, in points × the page's speed)
//   b l|r 1|0    left / right button down or up
//   w n          wheel notches (+ away from the player)
//   k vk 1|0     a key down or up (Windows virtual-key code)
// Keys the page still holds when it leaves are released. Log tag: [remote-keys].

extension RemotePadServer {
    /// A message from a joined keys page. On the server's queue.
    static func handleKeys(_ text: String, held: inout Set<Int32>) {
        let p = text.split(separator: " ")
        guard let op = p.first else { return }
        switch op {
        case "m" where p.count == 3:
            if let dx = Int32(p[1]), let dy = Int32(p[2]), abs(dx) < 2000, abs(dy) < 2000 {
                HardwareInput.shared.postRelative(dx, dy)
            }
        case "b" where p.count == 3:
            let down = p[2] == "1"
            let flags: UInt32 = p[1] == "l" ? (down ? 0x0002 : 0x0004) : (down ? 0x0008 : 0x0010)
            winios_pointer(0, 0, flags, 0)
        case "w" where p.count == 2:
            if let n = Int32(p[1]), n != 0, abs(n) <= 10 {
                winios_pointer(0, 0, 0x0800, UInt32(bitPattern: n * 120))
            }
        case "k" where p.count == 3:
            guard let vk = Int32(p[1]), (0x08...0xFE).contains(vk) else { return }
            let down = p[2] == "1"
            if down { held.insert(vk) } else { held.remove(vk) }
            winios_post_key(vk, down ? 1 : 0)
        default: break
        }
    }

    static func releaseKeys(_ held: Set<Int32>) {
        for vk in held { winios_post_key(vk, 0) }
    }

    static func keysPage(socketPort: UInt16) -> String {
        """
        <!doctype html><html><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no,viewport-fit=cover">
        <meta name="apple-mobile-web-app-capable" content="yes">
        <title>EmuPC touchpad</title>
        <style>
        html,body{margin:0;height:100%;background:#111;color:#eee;font:600 15px -apple-system,system-ui;overflow:hidden;-webkit-user-select:none;user-select:none}
        #status{position:fixed;top:env(safe-area-inset-top,8px);left:0;right:0;text-align:center;font-size:13px;color:#999;padding:6px}
        #wrap{position:fixed;inset:34px 10px 10px 10px;display:flex;gap:10px}
        #pad{flex:1.4;border-radius:18px;background:#1d1d22;border:1px solid #333;position:relative}
        #pad span{position:absolute;bottom:10px;left:0;right:0;text-align:center;color:#555;font-size:12px}
        #keys{flex:1;display:grid;grid-template-columns:repeat(4,1fr);gap:8px;align-content:start;overflow:auto}
        .k{background:#2a2a30;border:1px solid #444;border-radius:12px;height:52px;display:flex;align-items:center;justify-content:center}
        .k.on{background:#5a5a66;border-color:#999}
        .wide{grid-column:span 2}
        </style></head><body>
        <div id="status">Connecting…</div>
        <div id="wrap"><div id="pad"><span>Drag to move · tap to click · two-finger tap for right click · two-finger drag to scroll</span></div><div id="keys"></div></div>
        <script>
        const KEYS=[['Esc',27],['Tab',9],['Enter',13],['Space',32],['1',49],['2',50],['3',51],['4',52],['5',53],['E',69],['R',82],['F',70],['Q',81],['I',73],['M',77],['J',74],['Shift',160],['Ctrl',162],['Alt',164],['F5',116],['F9',120],['Left',37],['Up',38],['Right',39],['Down',40],['L click','L'],['R click','R']];
        const keys=document.getElementById('keys'),pad=document.getElementById('pad'),status=document.getElementById('status');
        let ws,joined=false;
        function tx(m){if(ws&&ws.readyState==1&&joined)ws.send(m)}
        KEYS.forEach(([label,code])=>{const d=document.createElement('div');d.className='k'+(String(code).length==1&&isNaN(code)?' wide':'');d.textContent=label;keys.appendChild(d);
          const on=e=>{e.preventDefault();d.classList.add('on');tx(code=='L'?'b l 1':code=='R'?'b r 1':'k '+code+' 1')};
          const off=e=>{if(!d.classList.contains('on'))return;d.classList.remove('on');tx(code=='L'?'b l 0':code=='R'?'b r 0':'k '+code+' 0')};
          d.addEventListener('pointerdown',on);d.addEventListener('pointerup',off);d.addEventListener('pointercancel',off);d.addEventListener('pointerleave',off)});
        const pts=new Map();let moved=0,start=0,maxPts=0,scrollY=null,carry=[0,0];const speed=2.2;
        pad.addEventListener('pointerdown',e=>{e.preventDefault();pad.setPointerCapture(e.pointerId);pts.set(e.pointerId,[e.clientX,e.clientY]);
          if(pts.size==1){moved=0;start=Date.now();maxPts=1}else maxPts=Math.max(maxPts,pts.size);scrollY=null});
        pad.addEventListener('pointermove',e=>{const p=pts.get(e.pointerId);if(!p)return;e.preventDefault();
          const dx=e.clientX-p[0],dy=e.clientY-p[1];pts.set(e.pointerId,[e.clientX,e.clientY]);moved+=Math.abs(dx)+Math.abs(dy);
          if(pts.size==1){carry[0]+=dx*speed;carry[1]+=dy*speed;const ix=Math.trunc(carry[0]),iy=Math.trunc(carry[1]);
            if(ix||iy){carry[0]-=ix;carry[1]-=iy;tx('m '+ix+' '+iy)}}
          else if(pts.size==2){scrollY=(scrollY||0)+dy;if(Math.abs(scrollY)>30){tx('w '+(scrollY>0?-1:1));scrollY=0}}});
        function lift(e){if(!pts.delete(e.pointerId))return;
          if(pts.size==0&&moved<12&&Date.now()-start<300){const b=maxPts>=2?'r':'l';tx('b '+b+' 1');setTimeout(()=>tx('b '+b+' 0'),40)}}
        pad.addEventListener('pointerup',lift);pad.addEventListener('pointercancel',lift);
        ['touchstart','touchmove'].forEach(n=>document.addEventListener(n,e=>e.preventDefault(),{passive:false}));
        function connect(){
          const token=new URLSearchParams(location.search).get('t')||'';
          ws=new WebSocket(`ws://${location.hostname}:\(socketPort)/`);
          let id=localStorage.getItem('madeira-keys-id');if(!id){id=Math.random().toString(36).slice(2,12);localStorage.setItem('madeira-keys-id',id)}
          ws.onopen=()=>ws.send(token+'|'+(navigator.platform||'Phone')+'|'+id+'|keys');
          ws.onmessage=e=>{const m=String(e.data);
            if(m=='keys'){joined=true;status.textContent='Connected: touchpad and keys'}
            else if(m=='denied')status.textContent='This code is out of date. Scan the QR code again.'};
          ws.onclose=()=>{joined=false;if(!/out of date/.test(status.textContent)){status.textContent='Reconnecting…';setTimeout(connect,1500)}}}
        connect();setInterval(()=>tx('p'),1000);
        </script></body></html>
        """
    }
}
