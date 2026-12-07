// Theme switch: dark by default, light when picked (remembered).
(function () {
  var root = document.documentElement, b = document.querySelector('.theme');
  if (!b) return;
  function label() { var next = root.getAttribute('data-theme') === 'light' ? 'dark' : 'light'; b.setAttribute('aria-label', 'Switch to ' + next + ' theme'); b.title = 'Switch to ' + next + ' theme'; }
  label();
  b.addEventListener('click', function () {
    var light = root.getAttribute('data-theme') !== 'light';
    if (light) root.setAttribute('data-theme', 'light'); else root.removeAttribute('data-theme');
    try { localStorage.setItem('theme', light ? 'light' : 'dark'); } catch (e) {}
    var m = document.querySelector('meta[name="theme-color"]'); if (m) m.content = light ? '#f7f4ee' : '#161513';
    label();
  });
  if (root.getAttribute('data-theme') === 'light') { var m = document.querySelector('meta[name="theme-color"]'); if (m) m.content = '#f7f4ee'; }
})();

(function () {
  var REPO = 'yabdelsa2862-lab/EmuPC';
  function el(tag, cls, text) { var e = document.createElement(tag); if (cls) e.className = cls; if (text != null) e.textContent = text; return e; }

  // Phone menu
  var btn = document.querySelector('.menu'), nav = document.querySelector('.nav nav');
  if (btn && nav) btn.addEventListener('click', function () {
    var open = nav.classList.toggle('open');
    btn.setAttribute('aria-expanded', open ? 'true' : 'false');
  });

  // The latest release: direct IPA links and the Download page card
  var box = document.getElementById('releases');
  var direct = document.querySelectorAll('[data-latest-ipa]');
  if (!box && !direct.length) return;
  function mb(n) { return (n / 1048576).toFixed(0) + ' MB'; }
  function card(r, ipa) {
    var c = el('div', 'card rel');
    var top = el('div', 'top'); top.appendChild(el('span', 'tag', 'Latest version')); c.appendChild(top);
    c.appendChild(el('h3', null, r.name || r.tag_name));
    var date = new Date(r.published_at).toLocaleDateString(undefined, { year: 'numeric', month: 'short', day: 'numeric' });
    c.appendChild(el('p', 'meta', 'Released ' + date + (ipa ? ' · ' + ipa.name + ' · ' + mb(ipa.size) : '')));
    if (ipa && ipa.digest) {
      var digest = ipa.digest.replace(/^sha256:/, '');
      var h = el('div', 'hash');
      h.appendChild(el('code', null, 'SHA-256 ' + digest));
      var b = el('button', null, 'Copy');
      b.addEventListener('click', function () {
        try { navigator.clipboard.writeText(digest); b.textContent = 'Copied'; } catch (e) {}
        setTimeout(function () { b.textContent = 'Copy'; }, 1500);
      });
      h.appendChild(b); c.appendChild(h);
    }
    var row = el('div', 'row');
    if (ipa) { var d = el('a', 'btn primary', 'Download IPA'); d.href = ipa.browser_download_url; row.appendChild(d); }
    var n = el('a', 'btn ghost', 'Full release notes'); n.href = r.html_url; row.appendChild(n);
    c.appendChild(row);
    return c;
  }
  fetch('https://api.github.com/repos/' + REPO + '/releases/latest', { headers: { 'Accept': 'application/vnd.github+json' } })
    .then(function (r) { if (!r.ok) throw new Error(r.status); return r.json(); })
    .then(function (rel) {
      var ipa = (rel.assets || []).find(function (a) { return /\.ipa$/i.test(a.name); });
      if (ipa) direct.forEach(function (a) { a.href = ipa.browser_download_url; });
      if (box) { box.textContent = ''; box.appendChild(card(rel, ipa)); }
    })
    .catch(function () {
      if (!box) return;
      box.textContent = '';
      var c = el('div', 'card rel');
      c.appendChild(el('h3', null, 'Get the latest release'));
      c.appendChild(el('p', 'meta', 'The release couldn’t load here. Every version, with its SHA-256, is on GitHub.'));
      var a = el('a', 'btn primary', 'Open GitHub releases'); a.href = 'https://github.com/' + REPO + '/releases/latest';
      c.appendChild(a); box.appendChild(c);
    });
})();

// Scale the sideways iPhone frames (devices.css draws them at 868 × 428 px) to their box.
(function () {
  var boxes = document.querySelectorAll('.phone-land');
  if (!boxes.length) return;
  function fit() { boxes.forEach(function (b) { b.style.setProperty('--s', (b.clientWidth / 868).toFixed(4)); }); }
  fit();
  if (window.ResizeObserver) { var ro = new ResizeObserver(fit); boxes.forEach(function (b) { ro.observe(b); }); }
  else window.addEventListener('resize', fit);
})();

// Copy buttons (data-copy="text")
document.querySelectorAll('[data-copy]').forEach(function (b) {
  b.addEventListener('click', function () {
    try { navigator.clipboard.writeText(b.getAttribute('data-copy')); b.textContent = 'Copied'; } catch (e) {}
    setTimeout(function () { b.textContent = 'Copy'; }, 1500);
  });
});

// Sections rise in as they scroll into view (Apple-style); off with reduced motion.
(function () {
  if (!('IntersectionObserver' in window) || matchMedia('(prefers-reduced-motion: reduce)').matches) return;
  var items = document.querySelectorAll('main section .wrap > *, .cta');
  document.documentElement.classList.add('js');
  var io = new IntersectionObserver(function (es) {
    es.forEach(function (e) { if (e.isIntersecting) { e.target.classList.add('in'); io.unobserve(e.target); } });
  }, { rootMargin: '0px 0px -8% 0px' });
  items.forEach(function (n) { n.classList.add('reveal'); io.observe(n); });
})();
