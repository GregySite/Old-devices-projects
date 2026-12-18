/* iPad 3 / iOS 9 dashboard: strict ES5 (no fetch, let, const, =>, template strings). */
(function () {
  'use strict';

  var $ = function (id) { return document.getElementById(id); };
  var DAYS = ['Sunday', 'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday'];
  var DAYS_SHORT = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'];
  var MONTHS = ['January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September', 'October', 'November', 'December'];
  var clockOffset = 0; // offset between the server's clock and the iPad's
  var configRev = null, tickerSpeed = 1.6, weatherDays = 5, showChecked = true, lastScreen = null;

  function pad(n) { return n < 10 ? '0' + n : '' + n; }
  function esc(s) { return String(s).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;'); }

  function api(method, path, body, cb) {
    var xhr = new XMLHttpRequest();
    xhr.open(method, path, true);
    xhr.timeout = 20000;
    xhr.onreadystatechange = function () {
      if (xhr.readyState !== 4) return;
      var data = null;
      try { data = JSON.parse(xhr.responseText); } catch (e) { data = null; }
      cb(xhr.status >= 200 && xhr.status < 300 && data && !data.error ? null : (data && data.error) || ('HTTP ' + xhr.status), data);
    };
    if (body) { xhr.setRequestHeader('Content-Type', 'application/json'); xhr.send(JSON.stringify(body)); }
    else xhr.send(null);
  }

  // Instant tap: iOS 9's web view waits ~0.3 s before passing on a "click".
  // React as soon as the finger lifts (touchend), unless the finger moved (scrolling).
  // On the iPad 3, every text or HTML change makes part of the screen be recomputed and redrawn,
  // even if the content is identical (measured: the date rewritten every second = 40 % of the CPU).
  // So the screen is only touched when the content really changes.
  function setText(el, t) { if (el.__t !== t) { el.__t = t; el.textContent = t; } }
  function setHtml(el, h) { if (el.__h === h) return false; el.__h = h; el.innerHTML = h; return true; }
  function onTap(el, fn) {
    var sx = 0, sy = 0, moved = false;
    el.addEventListener('touchstart', function (e) { var t = e.touches[0]; sx = t.clientX; sy = t.clientY; moved = false; }, false);
    el.addEventListener('touchmove', function (e) { var t = e.touches[0]; if (Math.abs(t.clientX - sx) > 10 || Math.abs(t.clientY - sy) > 10) moved = true; }, false);
    el.addEventListener('touchend', function (e) { if (moved) return; e.preventDefault(); fn.call(el, e); }, false);
    el.addEventListener('click', function (e) { fn.call(el, e); }, false);   // mouse (desktop browser)
  }

  function setStatus(msg) { $('status').textContent = msg || ' '; }

  // ---------- clock ----------
  // Rolling clock: each digit sits in its own cell; when it changes, the old one moves down
  // and leaves through the bottom while the new one comes in from the top. Only the digits that change move.
  var clockShown = '', shabbatOn = false;
  // Hebrew date (changes at sunset): Hebrew above, English transliteration below
  function applyHdate(h) {
    $('hd-he').textContent = h && h.he ? h.he : '';
    $('hd-en').textContent = h && h.en ? h.en : '';
    $('sh-hdate').textContent = h && h.en ? (h.he ? h.he + '  ·  ' : '') + h.en : '';
  }
  // Shabbat and holidays mode: a dedicated screen that covers everything (no active button, settings long-press included)
  function applyShabbat(sh) {
    var on = !!(sh && sh.active);
    if (on) {
      $('sh-title').textContent = sh.title || 'Shabbat Shalom';
      $('sh-label').textContent = sh.label && sh.label !== 'Shabbat' ? sh.label : ' ';
      $('sh-out').textContent = sh.havdalah ? 'Ends ' + (sh.havdalah_day ? sh.havdalah_day + ' ' : '') + sh.havdalah : '';
      $('shabbat-screen').className = 'on ' + $('clockbox').className;
      if (typeof closeTimer === 'function') closeTimer();
    } else {
      $('shabbat-screen').className = '';
    }
    if (on !== shabbatOn) { shabbatOn = on; tickClock(); }
  }
  function buildClock() {
    var h = '', i;
    for (i = 0; i < 5; i++) h += i === 2 ? '<span class="colon">:</span>' : '<span class="dg"><span class="dv">0</span></span>';
    $('clock').innerHTML = h + '<span class="ampm"></span>';
  }
  // 24 h format ("09:05") or 12 h ("9:05" + AM/PM), chosen in the settings
  var clock12 = false;
  function hhmm(d) {
    var h = d.getHours(), m = pad(d.getMinutes());
    if (!clock12) return { t: pad(h) + ':' + m, ap: '' };
    var h12 = h % 12 || 12;
    return { t: (h12 < 10 ? ' ' + h12 : '' + h12) + ':' + m, ap: h < 12 ? 'AM' : 'PM' };
  }
  function rollDigit(box, ch, animate) {
    var cur = box.lastChild;
    if (cur && cur.textContent === ch) return;
    var nx = document.createElement('span');
    nx.className = 'dv';
    nx.textContent = ch;
    if (!animate || !cur) { box.innerHTML = ''; box.appendChild(nx); return; }
    nx.style.webkitTransform = nx.style.transform = 'translate3d(0,-100%,0)';
    box.appendChild(nx);
    setTimeout(function () {
      box.className = 'dg roll';
      cur.style.webkitTransform = cur.style.transform = 'translate3d(0,100%,0)';
      cur.style.opacity = '0';
      nx.style.webkitTransform = nx.style.transform = 'translate3d(0,0,0)';
    }, 30);
    // end of the animation: the new digit leaves its separate layer (on the iPad, the block's shadow and gradient
    // are not applied to an animated layer: the minutes lost their shadow)
    setTimeout(function () {
      if (cur.parentNode === box) box.removeChild(cur);
      box.className = 'dg';
      nx.style.webkitTransform = nx.style.transform = '';
    }, 700);
  }
  // the shopping | home divider lines up with the space between the time and the weather (follows the clock's real width)
  var alignedAt = 0;
  function alignColumns() {
    var cb = $('clockbox'), r = cb.getBoundingClientRect(), w = Math.round(r.right - 12);
    if (!r.width || w < 280 || w > 620 || w === alignedAt) return;
    alignedAt = w;
    $('center').style.width = w + 'px';
    fitChips(); fitDevices();
  }
  window.addEventListener('resize', alignColumns, false);
  function tickClock() {
    var d = new Date(Date.now() + clockOffset), f = hhmm(d);
    var t = f.t + f.ap;
    if (t !== clockShown) {
      if (!$('clock').querySelector('.dg')) buildClock();
      var boxes = $('clock').querySelectorAll('.dg'), digits = f.t.replace(':', ''), i;
      boxes[0].style.display = digits.charAt(0) === ' ' ? 'none' : '';
      for (i = 0; i < 4; i++) rollDigit(boxes[i], digits.charAt(i), clockShown !== '' && digits.charAt(i) !== ' ');
      $('clock').querySelector('.ampm').textContent = f.ap;
      clockShown = t;
      setTimeout(alignColumns, 700);   // after the digits' animation
    }
    var ds = DAYS[d.getDay()] + ', ' + MONTHS[d.getMonth()] + ' ' + d.getDate();
    setText($('date'), ds);
    if (shabbatOn) { setText($('sh-clock'), f.t.replace(/^ /, '') + (f.ap ? ' ' + f.ap : '')); setText($('sh-date'), ds); }
  }

  // ---------- weather ----------
  var WMO = {
    0: ['☀️', 'Clear sky'], 1: ['🌤️', 'Mostly clear'], 2: ['⛅', 'Partly cloudy'], 3: ['☁️', 'Overcast'],
    45: ['🌫️', 'Fog'], 48: ['🌫️', 'Freezing fog'],
    51: ['🌦️', 'Light drizzle'], 53: ['🌦️', 'Drizzle'], 55: ['🌧️', 'Heavy drizzle'],
    61: ['🌧️', 'Light rain'], 63: ['🌧️', 'Rain'], 65: ['🌧️', 'Heavy rain'],
    66: ['🌧️', 'Freezing rain'], 67: ['🌧️', 'Freezing rain'],
    71: ['🌨️', 'Light snow'], 73: ['🌨️', 'Snow'], 75: ['❄️', 'Heavy snow'], 77: ['🌨️', 'Snow grains'],
    80: ['🌦️', 'Showers'], 81: ['🌧️', 'Showers'], 82: ['⛈️', 'Violent showers'],
    85: ['🌨️', 'Snow showers'], 86: ['🌨️', 'Snow showers'],
    95: ['⛈️', 'Thunderstorm'], 96: ['⛈️', 'Thunderstorm with hail'], 99: ['⛈️', 'Thunderstorm with hail']
  };
  function wmo(code, isDay) {
    var w = WMO[code] || ['☁️', 'Code ' + code];
    if (code === 0 && isDay === 0) return ['🌙', 'Clear sky'];
    return w;
  }

  function loadWeather() {
    api('GET', '/api/weather', null, function (err, w) {
      if (err) { $('w-desc').textContent = 'Weather unavailable (' + err + ')'; return; }
      var c = w.current, cw = wmo(c.weather_code, c.is_day);
      lastWeather = w; lastFxCode = c.weather_code; lastFxDay = c.is_day;
      setFx(fxKindOf(c.weather_code, isDayNow()));
      $('w-icon').textContent = cw[0];
      $('w-temp').textContent = Math.round(c.temperature_2m) + '°';
      $('w-desc').textContent = cw[1];
      $('sh-weather').textContent = cw[0] + ' ' + Math.round(c.temperature_2m) + '°';
      $('w-extra').textContent = 'Feels like ' + Math.round(c.apparent_temperature) + '°  ·  Wind ' + Math.round(c.wind_speed_10m) + ' km/h  ·  ' + c.relative_humidity_2m + ' %';
      var html = '', d = w.daily, i;
      for (i = 1; i < d.time.length && i <= weatherDays; i++) {
        var day = new Date(d.time[i] + 'T12:00:00'), dw = wmo(d.weather_code[i], 1);
        html += '<div class="w-day"><span class="d">' + DAYS_SHORT[day.getDay()] + '</span><span class="i">' + dw[0] + '</span>' +
          '<span class="t">' + Math.round(d.temperature_2m_max[i]) + '°<small>' + Math.round(d.temperature_2m_min[i]) + '°</small></span>' +
          '<span class="p">' + (d.precipitation_probability_max[i] ? d.precipitation_probability_max[i] + ' %' : '') + '</span></div>';
      }
      $('w-days').innerHTML = html;
      lastWeather = w;
      renderMore();
      applyBright(false);
    });
  }

  /* forecast corner: sunrise / sunset, then the events of the coming days
     (notable weather from the forecast, holidays from Hebcal); nothing if all is calm */
  var lastWeather = null, holidays = [], lastFxCode = null, lastFxDay = 1;
  function hhmmOf(iso) { var m = /T(\d\d):(\d\d)/.exec(iso || ''); return m ? fmtHM(+m[1], m[2]) : ''; }
  function fmtHM(h, mm) { return clock12 ? ((h % 12) || 12) + ':' + mm + (h < 12 ? ' am' : ' pm') : h + ':' + mm; }
  function fmtHour(h) { h = +h; return clock12 ? ((h % 12) || 12) + (h < 12 ? 'am' : 'pm') : h + ':00'; }
  function dayWord(iso) {
    var t = new Date(), d = new Date(iso + 'T12:00:00');
    var diff = Math.round((d - new Date(t.getFullYear(), t.getMonth(), t.getDate(), 12)) / 86400000);
    return diff <= 0 ? 'today' : diff === 1 ? 'tomorrow' : 'on ' + DAYS[d.getDay()];
  }
  function renderMore() {
    var w = lastWeather; if (!w) return;
    var d = w.daily, sun = '';
    if (d.sunrise && d.sunset) sun = '<span class="up"><i>&#9728;&#xFE0F;</i>' + hhmmOf(d.sunrise[0]) + '</span><span class="down"><i>&#127769;</i>' + hhmmOf(d.sunset[0]) + '</span>';
    else if (d.sunset) sun = '<span class="down"><i>&#127769;</i>' + hhmmOf(d.sunset[0]) + '</span>';
    $('w-sun').innerHTML = sun;
    var ev = [], got = {}, i, n = Math.min(d.time.length, weatherDays + 1);
    function add(k, i, ico, txt, cls) { if (got[k]) return; got[k] = 1; ev.push({ i: i, h: '<div class="ev ' + (cls || '') + '"><span class="ei">' + ico + '</span>' + txt + '</div>' }); }
    for (i = 0; i < n; i++) {
      var c = d.weather_code[i], dw = dayWord(d.time[i]);
      if (c >= 95) add('storm', i, '&#9928;&#xFE0F;', 'Thunderstorm ' + dw, 'warn');
      else if ((c >= 71 && c <= 77) || c === 85 || c === 86) add('snow', i, '&#10052;&#xFE0F;', 'Snow ' + dw, 'cold');
      if (d.precipitation_probability_max[i] >= 60) add('rain', i, '&#9748;&#xFE0F;', 'Rain ' + dw + ' (' + d.precipitation_probability_max[i] + ' %)', 'rain');
      if (d.temperature_2m_max[i] >= 35) add('chaud', i, '&#128293;', 'Heat wave ' + dw + ' (' + Math.round(d.temperature_2m_max[i]) + '°)', 'warn');
      if (d.temperature_2m_min[i] <= 3) add('froid', i, '&#129398;', 'Severe cold ' + dw + ' (' + Math.round(d.temperature_2m_min[i]) + '°)', 'cold');
      if (d.wind_speed_10m_max && d.wind_speed_10m_max[i] >= 50) add('wind', i, '&#128168;', 'Strong wind ' + dw + ' (' + Math.round(d.wind_speed_10m_max[i]) + ' km/h)', 'warn');
    }
    for (i = 0; i < holidays.length; i++) {
      var hd = holidays[i];
      add('f' + hd.title, -1 + i * 0.01, '&#10017;&#xFE0F;', hd.title + ' ' + dayWord(hd.date), 'holiday');
    }
    ev.sort(function (a, b) { return a.i - b.i; });
    var html = '';
    for (i = 0; i < ev.length && i < 1; i++) html += ev[i].h;   // a single line: the band cannot grow
    $('w-ev').innerHTML = html;
  }
  function loadEvents() {
    api('GET', '/api/events', null, function (err, e) {
      if (err || !e) return;
      holidays = e.events || [];
      renderMore();
    });
  }

  // ---------- animated sky in the band (follows the current weather) ----------
  // Few elements and only CSS position/opacity animations (done by the graphics chip):
  // the iPad 3 does not heat up. On clear nights, a shooting star goes by about every minute.
  var fxKind = '', fxOn = true, fxTimer = null;
  function rnd(a, b) { return a + Math.random() * (b - a); }
  function fxEl(cls, css) { var e = document.createElement('i'); e.className = cls; e.style.cssText = css; $('fx').appendChild(e); return e; }
  function fxKindOf(code, day) {
    if (code >= 95) return 'storm';
    if ((code >= 71 && code <= 77) || code === 85 || code === 86) return 'snow';
    if ((code >= 51 && code <= 67) || (code >= 80 && code <= 82)) return 'rain';
    if (code === 45 || code === 48) return 'fog';
    if (code >= 3) return day ? 'clouds' : 'cloudsnight';
    if (code === 2) return day ? 'partly' : 'cloudsnight';      /* partly cloudy: sunny spells */
    return day ? 'sun' : 'night';
  }
  // dawn and dusk: around sunrise (from 45 min before to 30 min after) and sunset (30 min before to 45 min after),
  // the sky slowly lightens or darkens: pink-orange horizon, fading stars. f = 0..1 within the phase.
  var fxPhase = '', fxPhaseF = 0;
  function skyPhase() {
    var d = lastWeather && lastWeather.daily, t = Date.now(), M = 60000;
    if (!d || !d.sunrise || !d.sunset) return ['', 0];
    var sr = new Date(d.sunrise[0]).getTime(), ss = new Date(d.sunset[0]).getTime();
    if (t >= sr - 45 * M && t <= sr + 30 * M) return ['dawn', (t - (sr - 45 * M)) / (75 * M)];
    if (t >= ss - 30 * M && t <= ss + 45 * M) return ['dusk', (t - (ss - 30 * M)) / (75 * M)];
    return ['', 0];
  }
  function fxClass() {
    var box = $('fx'), p = skyPhase(), live = / live/.test(box.className) ? ' live' : '';
    fxPhase = fxKind === 'off' ? '' : p[0]; fxPhaseF = p[1];
    box.className = 'fx-' + fxKind + (fxPhase ? ' ph-' + fxPhase : '') + live;
    var g = $('fx-horizon');
    if (fxPhase) {
      if (!g) { g = document.createElement('i'); g.id = 'fx-horizon'; box.insertBefore(g, box.firstChild); }
      /* dawn: the horizon rises then fades in full daylight; dusk: the reverse */
      var k = fxPhase === 'dawn' ? Math.sin(Math.PI * Math.min(1, fxPhaseF * 1.1)) : Math.sin(Math.PI * Math.min(1, fxPhaseF * 1.1));
      g.style.opacity = (0.25 + 0.75 * k).toFixed(2);
      var st = box.querySelectorAll('.star'), j, fade = fxPhase === 'dawn' ? 1 - fxPhaseF : fxPhaseF;
      for (j = 0; j < st.length; j++) st[j].style.visibility = Math.random() < fade ? '' : 'hidden';
    } else if (g) g.parentNode.removeChild(g);
  }
  // day or night from the real time and the sunrise / sunset times (even if the weather received is old)
  function isDayNow() {
    var d = lastWeather && lastWeather.daily, now = new Date(), m = now.getHours() * 60 + now.getMinutes();
    var hm = function (iso) { var r = /T(\d\d):(\d\d)/.exec(iso || ''); return r ? +r[1] * 60 + +r[2] : null; };
    var sr = d && d.sunrise ? hm(d.sunrise[0]) : null, ss = d && d.sunset ? hm(d.sunset[0]) : null;
    if (sr === null || ss === null) { sr = 6 * 60; ss = 17 * 60; }
    return m >= sr && m < ss ? 1 : 0;
  }
  setInterval(function () {
    if (lastFxCode !== null) setFx(fxKindOf(lastFxCode, isDayNow()));   // day / night switch on time, without waiting for the weather
    if (fxKind && fxKind !== 'off') fxClass();
  }, 60000);
  function setFx(kind) {
    if (!fxOn) kind = 'off';
    if (kind === fxKind) { fxClass(); return; }
    fxKind = kind;
    var box = $('fx'), i;
    box.innerHTML = ''; box.className = 'fx-' + kind;
    if (kind === 'off') return;
    var ph = skyPhase()[0];
    if (kind === 'night' || kind === 'cloudsnight' || ((kind === 'sun' || kind === 'clouds' || kind === 'partly') && ph)) {
      for (i = 0; i < (kind === 'night' ? 30 : 16); i++)
        fxEl('star', 'opacity:' + rnd(.35, 1).toFixed(2) + ';left:' + rnd(0, 100) + '%;top:' + rnd(2, 92) + '%;-webkit-animation-delay:' + rnd(0, 4) + 's;-webkit-animation-duration:' + rnd(2.5, 5) + 's;' +
          (Math.random() < .2 ? 'width:3px;height:3px;' : ''));
    }
    if (kind === 'sun') { fxEl('sunglow', ''); fxEl('rays', ''); }
    if (kind === 'partly') fxEl('sunglow', '');
    fxClass();
    if (kind === 'clouds' || kind === 'partly' || kind === 'cloudsnight' || kind === 'rain' || kind === 'storm' || kind === 'fog')
      for (i = 0; i < (kind === 'fog' ? 4 : 6); i++)
      {
        if (kind === 'fog') { fxEl('mist', 'top:' + rnd(-10, 60) + '%;left:' + rnd(-30, 100).toFixed(1) + '%;width:' + Math.round(rnd(400, 680)) + 'px;'); continue; }
        /* three planes: far (high, small), middle, near (lower, big) */
        var dep = 1 + (i % 3), sc = [0, .7, 1, 1.35][dep];
        var cl = fxEl('cloud d' + dep, 'top:' + Math.round([0, 6, 20, 34][dep] + rnd(-6, 8)) + '%;left:' + rnd(-30, 100).toFixed(1) + '%;' +
          'width:' + Math.round(rnd(130, 200) * sc) + 'px;height:' + Math.round(rnd(30, 40) * sc) + 'px;');
        cl.appendChild(document.createElement('b'));          /* drop shadow under the cloud */
        cl.__dep = dep;
      }
    if (kind === 'rain' || kind === 'storm')
      for (i = 0; i < 30; i++)
        fxEl('drop', 'left:' + rnd(0, 100) + '%;-webkit-animation-delay:-' + rnd(0, 1) + 's;-webkit-animation-duration:' + rnd(.6, 1) + 's;');
    if (kind === 'snow')
      for (i = 0; i < 28; i++)
        fxEl('flake', 'left:' + rnd(0, 100) + '%;-webkit-animation-delay:-' + rnd(0, 9) + 's;-webkit-animation-duration:' + rnd(6, 10) + 's;' +
          'width:' + Math.round(rnd(3, 6)) + 'px;height:' + Math.round(rnd(3, 6)) + 'px;');
  }
  // every minute, 10 s of animation: the rest of the time the sky is still (the iPad 3's compositor rests)
  function fxMoment() {
    var box = $('fx');
    if (fxKind === 'off' || !fxKind || asleep) return;    // black screen (sleep, night): nothing to animate
    box.className = box.className.replace(/ live/g, '') + ' live';
    // the clouds move a little (10 s slide, done by the graphics chip); once out on the right, they start again from the left
    var cl = box.querySelectorAll('.cloud, .mist'), j;
    for (j = 0; j < cl.length; j++) {
      var x = cl[j].__x || 0, left = parseFloat(cl[j].style.left) || 0;
      if (left * 10.24 + x > 1100) { cl[j].style.webkitTransition = 'none'; x = -(left * 10.24) - 560; cl[j].style.webkitTransform = 'translate3d(' + x + 'px,0,0)'; }
      x += rnd(40, 90) * ([1, .5, 1, 1.6][cl[j].__dep || 0]); cl[j].__x = x;   /* nearby clouds move faster */
      (function (el, nx) { setTimeout(function () { el.style.webkitTransition = ''; el.style.webkitTransform = 'translate3d(' + nx + 'px,0,0)'; }, 50); })(cl[j], Math.round(x));
    }
    if (fxKind === 'night') setTimeout(function () {
      var e = fxEl('shoot', 'left:' + rnd(30, 95) + '%;top:' + rnd(0, 35) + '%;');
      setTimeout(function () { if (e.parentNode) e.parentNode.removeChild(e); }, 1600);
    }, rnd(1, 6) * 1000);
    if (fxKind === 'storm') setTimeout(function () {
      var e = fxEl('flash', '');
      setTimeout(function () { if (e.parentNode) e.parentNode.removeChild(e); }, 900);
    }, rnd(1, 7) * 1000);
    setTimeout(function () { box.className = box.className.replace(/ live/g, ''); }, 10000);
  }
  setInterval(fxMoment, 60000);
  window.fxTest = function (k, ph, f) {     // test: fxTest('sun', 'dawn', 0.4)
    if (ph) { skyPhase = function () { return [ph, f || 0.5]; }; }
    fxKind = ''; setFx(k); fxMoment();
  };   // manual test: fxTest('night'), 'rain', 'snow', 'storm', 'sun', 'clouds', 'fog'

  // ---------- news ----------
  var tickerX = 0, tickerW = 0, tickerTimer = null;
  // ---------- bottom band: Shabbat on the candle-lighting day (and until havdalah), otherwise hourly weather ----------
  function stopTicker() {
    if (tickerTimer) { clearInterval(tickerTimer); tickerTimer = null; }
    $('ticker-inner').style.webkitTransform = $('ticker-inner').style.transform = '';
  }
  function loadBand() {
    api('GET', '/api/band', null, function (err, b) {
      if (err || !b) return;
      if (b.mode === 'news') { $('ticker-inner').className = ''; loadNews(); return; }
      stopTicker();
      var t = $('ticker-inner'), html = '', i;
      if (b.mode === 'shabbat') {
        t.className = 'band shabbat';
        html = '<span class="star">✡</span>' +
          (b.phase === 'entry'
            ? '<b>' + esc(b.label) + '</b><span class="sep">·</span>Starts <b>' + esc(b.candles) + '</b>' + (b.havdalah ? '<span class="sep">·</span>Ends <b>' + esc(b.havdalah) + '</b>' : '')
            : 'Shabbat Shalom<span class="sep">·</span><b>' + esc(b.label) + '</b>' + (b.havdalah ? '<span class="sep">·</span>Ends <b>' + esc(b.havdalah) + '</b>' : ''));
      } else if (b.mode === 'hourly') {
        t.className = 'band hourly';
        for (i = 0; i < b.hours.length; i++) {
          var h = b.hours[i], w = wmo(h.code, h.day);
          html += '<span class="hr"><span class="hh">' + (i === 0 ? 'Now' : fmtHour(h.h)) + '</span><span class="hi">' + w[0] + '</span>' +
                  '<span class="ht">' + h.t + '°</span>' + (h.p >= 20 ? '<span class="hp">' + h.p + ' %</span>' : '') + '</span>';
        }
      } else { t.className = 'band'; html = ''; }
      t.innerHTML = html;
    });
  }
  function loadNews() {
    api('GET', '/api/news', null, function (err, n) {
      if (err || !n.items.length) { $('ticker-inner').textContent = 'News unavailable'; return; }
      var html = '', i, src = '';
      for (i = 0; i < n.items.length; i++) {
        if (n.items[i].source !== src) { src = n.items[i].source; html += '<span class="src">' + esc(src) + '</span>'; }
        else html += '<span class="src">•</span>';
        html += esc(n.items[i].title);
      }
      $('ticker-inner').innerHTML = html;
      tickerX = 0; tickerW = $('ticker-inner').offsetWidth;
      if (!tickerTimer) tickerTimer = setInterval(stepTicker, 30);
    });
  }
  function stepTicker() {
    tickerX -= tickerSpeed;
    if (-tickerX > tickerW) tickerX = 0;
    $('ticker-inner').style.webkitTransform = 'translate3d(' + tickerX + 'px,0,0)';
    $('ticker-inner').style.transform = 'translate3d(' + tickerX + 'px,0,0)';
  }

  // ---------- shopping list (Keep) ----------
  var keepEnabled = false;
  // Quick items: one button per item from the settings, grey if it is not in the Keep list, lit if it is.
  // A tap adds it to the (shared) Keep list or removes it. The note's other items follow, lit.
  var lastListHtml = '';
  function renderList(k) {
    if (!k.configured) return;
    var html = '', i, left = 0, chips = k.chips || [], others = k.others || [];
    for (i = 0; i < k.items.length; i++) if (!k.items[i].checked) left++;
    for (i = 0; i < chips.length; i++) html += chipHtml(chips[i].name, chips[i].on ? chips[i].qty || 1 : 0, 'data-name="' + esc(chips[i].name) + '"', '', chips[i].img);
    // items added to the list (other than the fixed ones): same button as the others (image + name below), after them
    for (i = 0; i < others.length; i++) html += chipHtml(others[i].text, others[i].qty || 1, 'data-id="' + esc(others[i].id) + '"', ' added', others[i].img);
    if (!html) html = '<div class="placeholder">No quick items.<br>Add them in the settings (⚙).</div>';
    // nothing changed since the last read: leave the screen alone (otherwise the images flicker)
    if (html !== lastListHtml || !$('list').firstChild) { lastListHtml = html; $('list').innerHTML = html; fitChips(); }
    if (k.title) $('list-title').textContent = k.title;
    setText($('list-count'), left ? String(left) : '');   // just the number of items to buy
    $('list-count').style.display = left ? '' : 'none';
  }
  // An item button: tap = +1 (adds it if grey), small "-" at the top left = -1 (at 1: removes it).
  // The quantity shows as a badge at the top right from 2 up.
  // Icons: Twemoji (https://github.com/jdecked/twemoji), CC-BY 4.0 licence, copied onto the iPad (www/img/tw)
  function chipHtml(name, qty, attr, extra, img) {
    return '<div class="chip' + (qty ? ' on' : '') + (qty > 1 ? ' q' : '') + (img ? '' : ' noimg') + extra + '" ' + attr + ' data-qty="' + qty + '" data-img="' + esc(img || '') + '">' +
      '<span class="box">' + (img ? '<img class="ci" src="img/tw/' + esc(img) + '.png" alt="">' : '') + '<span class="nm">' + esc(name) + '</span></span>' +
      (qty ? '<i class="minus">−</i>' : '') + (qty > 1 ? '<b class="qty">×' + qty + '</b>' : '') + '</div>';
  }
  // height of the item buttons: the largest (72 px max, 40 min) that fits everything without scrolling (real measurement).
  // The "other" items keep a smaller size set by the stylesheet.
  // size of the buttons: the largest (96 px high at most, 44 at least) that fits everything without scrolling
  function fitChips() {
    // every button (fixed and added) has the same size: the largest that fits everything without scrolling.
    // If there are too many items for 3 columns, switch to 4, then 5 columns.
    var box = $('list'), chips = box.querySelectorAll('.chip'), boxes = box.querySelectorAll('.chip .box'), n = boxes.length, i, h, cols;
    if (!n) return;
    for (cols = 3; cols <= 5; cols++) {
      for (i = 0; i < chips.length; i++) chips[i].style.width = (100 / cols) + '%';
      for (h = 96; h >= 44; h -= 2) {
        var fs = h >= 80 ? 15 : h >= 66 ? 13 : 12, im = Math.max(16, Math.min(Math.round(h * 0.5), h - fs - 18));
        for (i = 0; i < n; i++) {
          var b = boxes[i], img = b.firstChild.tagName === 'IMG' ? b.firstChild : null;
          b.style.height = h + 'px';
          if (img) { img.style.width = img.style.height = im + 'px'; b.lastChild.style.fontSize = fs + 'px'; }
          else b.lastChild.style.fontSize = Math.round(h * 0.21) + 'px';
        }
        if (box.scrollHeight <= box.clientHeight + 1) { fitNames(); return; }
        if (h <= 60 && cols < 5) break;            // rather one more column than tiny buttons
      }
    }
    fitNames();
  }
  // name too long for its button: shrink it (down to 9 px) rather than cut it
  function fitNames() {
    var nm = $('list').querySelectorAll('.chip .nm'), i, f;
    for (i = 0; i < nm.length; i++) {
      f = parseInt(nm[i].style.fontSize, 10) || 15;
      while (nm[i].scrollWidth > nm[i].clientWidth + 1 && f > 9) { f--; nm[i].style.fontSize = f + 'px'; }
    }
  }
  window.addEventListener('resize', fitChips, false);
  function loadList() {
    if (!keepEnabled || keepPending()) return;
    api('GET', '/api/keep', null, function (err, k) {
      if (err) { setStatus('Keep: ' + err); return; }
      renderList(k);
    });
  }
  // Taps change the screen right away and add up; the total goes to Keep 0.8 s after the last tap
  // (Keep takes 1 to 3 s to answer). Meanwhile, automatic refreshes do not overwrite the screen.
  var keepQueue = {}, keepOrder = [], keepBusy = false, keepTimer = null;
  function keepPending() { return keepBusy || keepOrder.length > 0; }
  function keepFlush() {
    if (keepBusy || !keepOrder.length) return;
    var key = keepOrder.shift(), job = keepQueue[key];
    delete keepQueue[key];
    if (!job.delta) { keepFlush(); return; }
    keepBusy = true;
    api('POST', '/api/keep/chip', job.name !== null ? { name: job.name, delta: job.delta } : { id: job.id, delta: job.delta }, function (err, k) {
      keepBusy = false;
      if (err) setStatus('Keep: ' + err);
      if (keepOrder.length) { keepFlush(); return; }
      if (err) loadList(); else renderList(k);
    });
  }
  onTap($('list'), function (ev) {
    var el = ev.target, minus = / ?minus/.test(el.className || '');
    while (el && el !== this && !el.getAttribute('data-id') && !el.getAttribute('data-name')) el = el.parentNode;
    if (!el || el === this) return;
    var name = el.getAttribute('data-name'), id = el.getAttribute('data-id'), q = +el.getAttribute('data-qty') + (minus ? -1 : 1);
    if (q < 0) return;
    var tmp = document.createElement('div');
    tmp.innerHTML = chipHtml(el.querySelector('.nm').textContent, q, name !== null ? 'data-name="' + esc(name) + '"' : 'data-id="' + esc(id) + '"',
                             / added/.test(el.className) ? ' added' : '', el.getAttribute('data-img'));
    el.parentNode.replaceChild(tmp.firstChild, el);
    lastListHtml = '';                     // the screen was changed by hand: the next read redraws it
    fitChips();
    var key = name !== null ? 'n:' + name : 'i:' + id;
    if (!keepQueue[key]) { keepQueue[key] = { name: name, id: id, delta: 0 }; keepOrder.push(key); }
    keepQueue[key].delta += minus ? -1 : 1;
    clearTimeout(keepTimer);
    keepTimer = setTimeout(keepFlush, 800);
  });
  $('add-form').addEventListener('submit', function (ev) {
    ev.preventDefault();
    var txt = $('add-input').value.replace(/^\s+|\s+$/g, '');
    if (!txt || !keepEnabled) return;
    $('add-input').value = '';
    $('add-input').blur();
    $('add-pop').className = '';
    api('POST', '/api/keep/add', { text: txt }, function (err, k) {
      if (err) { setStatus('Keep: ' + err); return; }
      renderList(k);
    });
  }, false);

  // blue + in the title: opens the add window, the keyboard opens right away
  onTap($('add-open'), function () { $('add-pop').className = 'on'; $('add-input').value = ''; $('add-input').focus(); });
  onTap($('add-close'), function () { $('add-input').blur(); $('add-pop').className = ''; });

  // ---------- devices (Tuya) ----------
  var tuyaEnabled = false, devById = {};
  function fmtLeft(sec) {
    var m = Math.ceil(sec / 60);
    return m >= 60 ? Math.floor(m / 60) + ' h ' + pad(m % 60) : m + ' min';
  }
  function renderDevices(t) {
    if (!t.configured) return;
    var html = '', i;
    devById = {};
    for (i = 0; i < t.devices.length; i++) {
      var d = t.devices[i], sub = '';
      devById[d.id] = d;
      if (!d.online) sub = 'hors ligne';
      else if (d.timer && d.on && d.left > 0) sub = '⏱ ' + fmtLeft(d.left);
      // offline: always grey AND off (its last known state no longer means anything)
      html += '<div class="dev' + (d.on && d.online ? ' on' : '') + (d.online ? '' : ' err') + (d.timer ? ' timer' : '') + '" data-id="' + esc(d.id) + '">' +
        '<span class="btn"><span class="pw"></span></span><span class="n">' + esc(d.name) + (sub ? '<small>' + sub + '</small>' : '') + '</span></div>';
    }
    if (!html) html = '<div class="placeholder">' + (t.error ? 'Tuya: ' + esc(t.error) : 'No devices to show.<br>Choose them in the settings (⚙).') + '</div>';
    var ch = setHtml($('devices'), html);
    ch = renderGroups(t.groups || []) || ch;
    renderIndoor(t.indoor);
    if (ch) fitDevices();
    if (t.devices.length && t.error) setStatus('Tuya: ' + t.error);
    else if (/^Tuya/.test($('status').textContent)) setStatus('');
  }
  // Automatic layout based on the number of buttons: every grid is tried (1 row, 2 rows...),
  // the one giving the biggest buttons is kept, with balanced (7 = 4 + 3, not 5 + 2) and centred rows.
  function devLabel(size) {
    var fs = Math.max(12, Math.min(18, Math.round(size * 0.17)));
    return { fs: fs, h: Math.ceil(fs * 1.15 * 2) + 10 };   // name on 2 lines + margins
  }
  // Groups and devices share the Home panel: look for the largest button size
  // (from 128 px, or 84 px if there are groups, down to 36 px) for which EVERYTHING fits, by really measuring.
  // Groups are a bit bigger than devices; balanced and centred rows (7 = 4 + 3).
  function fitDevices() {
    var dbox = $('devices'), gbox = $('groups');
    var tiles = dbox.querySelectorAll('.dev'), gs = gbox.querySelectorAll('.grp'), n = tiles.length, ng = gs.length, i, d;
    if (!n && !ng) return;
    var W = dbox.clientWidth || gbox.clientWidth;
    function apply(d) {
      if (ng) {
        var g = Math.max(48, Math.min(n ? 84 : 110, Math.round(d * 1.15)));
        var per = Math.max(1, Math.floor(W / (g + 44))), rowsG = Math.ceil(ng / per);
        per = Math.ceil(ng / rowsG);
        for (i = 0; i < ng; i++) {
          gs[i].style.width = Math.floor(W / per) + 'px';
          gs[i].firstChild.style.fontSize = g + 'px';
          gs[i].firstChild.style.marginBottom = Math.round(g * 0.08) + 'px';
          gs[i].lastChild.style.fontSize = (g >= 70 ? 16 : 14) + 'px';
        }
      }
      if (n) {
        var c = Math.max(1, Math.floor(W / (d + 16))), r = Math.ceil(n / c), lab = devLabel(d);
        c = Math.ceil(n / r);
        for (i = 0; i < n; i++) {
          var t = tiles[i], b = t.firstChild;
          t.style.width = Math.floor(W / c) + 'px';
          t.style.paddingBottom = '8px';
          b.style.fontSize = d + 'px';   // the button and its symbol are sized in em
          b.style.marginBottom = Math.round(d * 0.08) + 'px';
          t.lastChild.style.fontSize = lab.fs + 'px';
        }
      }
    }
    for (d = ng ? 84 : 128; d >= 36; d -= 2) {
      apply(d);
      if (dbox.scrollHeight <= dbox.clientHeight + 1) break;
    }
  }
  window.addEventListener('resize', fitDevices, false);
  // indoor temperature (Tuya thermometer), below the outdoor weather
  function renderIndoor(ind) {
    var el = $('w-in');
    if (!ind) { setHtml(el, ''); return; }
    var t = String(ind.temp).replace('.', ',');
    setHtml(el, 'Indoors <b>' + esc(t) + '°</b>' + (ind.show_hum !== false && ind.hum !== null && ind.hum !== undefined ? '<span class="sep">·</span>💧 ' + ind.hum + ' %' : ''));
    if (el.className !== (ind.online ? '' : 'off')) el.className = ind.online ? '' : 'off';
  }

  // ---------- group buttons: big, green (turn on) or red (turn off) ----------
  var groupCount = 0;
  function renderGroups(gs) {
    var html = '', i;
    groupCount = gs.length;
    for (i = 0; i < gs.length; i++) {
      var g = gs[i], done = g.todo === 0;
      html += '<div class="grp ' + (g.action === 'on' ? 'g-on' : 'g-off') + (done ? ' done' : '') + '" data-g="' + g.index + '">' +
        '<span class="gi"><span class="pw"></span></span><span class="gn">' + esc(g.name) + '</span></div>';
    }
    if (!setHtml($('groups'), html)) return false;
    $('groups').style.display = html ? '' : 'none';
    fitGroups();
    return true;
  }
  function fitGroups() { fitDevices(); }
  onTap($('groups'), function (ev) {
    var el = ev.target;
    while (el && el !== this && el.getAttribute('data-g') === null) el = el.parentNode;
    if (!el || el === this || / pending/.test(el.className)) return;
    el.className += ' pending'; $('groups').__h = '';
    // several devices one after the other: give the server more time
    var xhr = new XMLHttpRequest();
    xhr.open('POST', '/api/tuya/group', true);
    xhr.timeout = 90000;
    xhr.onreadystatechange = function () {
      if (xhr.readyState !== 4) return;
      var t = null; try { t = JSON.parse(xhr.responseText); } catch (e) { t = null; }
      if (t && t.configured) renderDevices(t); else loadDevices();
      if (t && t.error) setStatus('Tuya: ' + t.error);
    };
    xhr.setRequestHeader('Content-Type', 'application/json');
    xhr.send(JSON.stringify({ index: +el.getAttribute('data-g') }));
  });
  function loadDevices() {
    if (!tuyaEnabled) return;
    api('GET', '/api/tuya', null, function (err, t) {
      // a Tuya error comes with the last known devices: show them anyway
      if (err && !(t && t.configured)) { setStatus('Tuya: ' + err); return; }
      renderDevices(t);
    });
  }
  function sendTuya(path, body, el) {
    if (el) { el.className += ' pending'; $('devices').__h = ''; }
    api('POST', path, body, function (err, t) {
      if (err) { setStatus('Tuya: ' + err); loadDevices(); return; }
      renderDevices(t);
    });
  }
  onTap($('devices'), function (ev) {
    var el = ev.target;
    while (el && el !== this && !el.getAttribute('data-id')) el = el.parentNode;
    if (!el || el === this || / (pending|err)/.test(el.className)) return;
    var d = devById[el.getAttribute('data-id')];
    if (d && d.timer) { openTimer(d); return; }
    sendTuya('/api/tuya/toggle', { id: d ? d.id : el.getAttribute('data-id') }, el);
  });

  // ---------- timer (Doud): On / Off / 15 / 30 / 60 min ----------
  var timerDev = null, timerClose = null;
  function openTimer(d) {
    timerDev = d;
    $('timer-name').textContent = d.name;
    $('timer-state').textContent = d.on ? (d.left > 0 ? 'On, turns off in ' + fmtLeft(d.left) : 'On') : 'Off';
    $('timer-pop').style.display = 'block';
    clearTimeout(timerClose);
    timerClose = setTimeout(closeTimer, 20000);   // closes by itself if forgotten
  }
  function closeTimer() { $('timer-pop').style.display = 'none'; timerDev = null; clearTimeout(timerClose); }
  onTap($('timer-pop'), function (ev) {
    var el = ev.target;
    if (el === this || el.className === 'close') { closeTimer(); return; }
    var m = el.getAttribute('data-m');
    if (m === null || !timerDev) return;
    var id = timerDev.id;
    closeTimer();
    var tile = document.querySelector('.dev[data-id="' + id + '"]');
    sendTuya('/api/tuya/timer', { id: id, minutes: +m }, tile);
  });

  // ---------- settings button: visible, or invisible and opened with a long press ----------
  var gearHidden = false, gearTimer = null;
  function gearDown(ev) {
    if (!gearHidden) return;
    clearTimeout(gearTimer);
    gearTimer = setTimeout(function () { location.href = '/settings?t=' + Date.now(); }, 900);   // always a new address: never an old version
  }
  function gearUp() { clearTimeout(gearTimer); }
  $('gear').addEventListener('click', function (ev) { ev.preventDefault(); if (!gearHidden) location.href = '/settings?t=' + Date.now(); }, false);
  $('gear').addEventListener('touchstart', gearDown, false);
  $('gear').addEventListener('mousedown', gearDown, false);
  $('gear').addEventListener('touchend', gearUp, false);
  $('gear').addEventListener('touchmove', gearUp, false);
  $('gear').addEventListener('mouseup', gearUp, false);
  $('gear').addEventListener('mouseleave', gearUp, false);

  // ---------- presence through the camera: screen sleeps without movement, wakes on the slightest movement ----------
  // The "Home" app sends kioskMotion() when the camera sees movement; the page decides on sleep
  // (black screen + minimum brightness). A touch and an alert wake it too. Paused during Shabbat.
  function kioskCmd(u) {
    var f = document.createElement('iframe');
    f.style.display = 'none'; f.src = u;
    document.body.appendChild(f);
    setTimeout(function () { if (f.parentNode) f.parentNode.removeChild(f); }, 1000);
  }
  var presence = { enabled: false, minutes: 5 }, presOn = false, lastSeen = Date.now(), asleep = false, camState = '';
  function presenceWake() {
    lastSeen = Date.now();
    if (!asleep) return;
    asleep = false;
    $('sleep-screen').className = '';
    if (bright.enabled) applyBright(true); else kioskCmd('kiosk://bright/restore');
  }
  // ---------- automatic brightness: follows sunrise and sunset (weather) ----------
  // 40-min transition centred on sunrise and on sunset; recomputed every minute, sent only if it changes
  var bright = { enabled: false, day: 80, night: 30 }, brightSent = -1;
  function brightTarget() {
    var w = lastWeather, now = new Date(), d = w && w.daily;
    if (!d || !d.sunrise || !d.sunset) return now.getHours() >= 7 && now.getHours() < 19 ? bright.day : bright.night;
    var sr = new Date(d.sunrise[0]).getTime(), ss = new Date(d.sunset[0]).getTime(), t = now.getTime(), R = 20 * 60000;
    var f;                                                        /* 0 = night, 1 = day */
    if (t <= sr - R || t >= ss + R) f = 0;
    else if (t < sr + R) f = (t - (sr - R)) / (2 * R);
    else if (t > ss - R) f = 1 - (t - (ss - R)) / (2 * R);
    else f = 1;
    return Math.round(bright.night + (bright.day - bright.night) * f);
  }
  function applyBright(force) {
    if (!bright.enabled || asleep) return;
    var v = brightTarget();
    if (force || Math.abs(v - brightSent) >= 2) { if (v !== brightSent) plog('brightness ' + v + ' %'); brightSent = v; kioskCmd('kiosk://bright/' + v); }
  }
  setInterval(function () { applyBright(false); }, 60000);
  function presenceSleep() {
    if (asleep) return;
    asleep = true;
    if (!nightOn) plog('sleep, no movement for ' + Math.round(presence.minutes * 60) + ' s');
    $('sleep-screen').className = 'on';
    kioskCmd('kiosk://bright/0');
  }
  // active only if enabled in the settings, and outside Shabbat
  function presenceApply() {
    var want = !!(presence.enabled && !shabbatOn);
    if (want !== presOn) {
      presOn = want;
      kioskCmd(want ? 'kiosk://cam/on' : 'kiosk://cam/off');
      if (!want) presenceWake();
      lastSeen = Date.now();
    }
  }
  function plog(m) { api('POST', '/api/kiosklog', { msg: m }, function () {}); }
  /* battery: the kiosk app answers kiosk://battery with kioskBattery(percent, state); state 2 = charging, 3 = full */
  window.kioskBattery = function (pct, st) {
    var b = $('batt');
    battLast = [pct, st];
    if (!window.battLogged) { window.battLogged = 1; plog('battery ' + pct + ' state ' + st); }
    if (pct < 0 || !battShow) { b.style.display = 'none'; return; }
    var ch = st === 2 || st === 3;
    b.style.display = 'inline-block';
    b.className = (ch ? 'charging' : '') + (pct <= 20 && !ch ? ' low' : '');
    $('batt-pct').innerHTML = pct;
    $('batt-fill').style.width = Math.max(4, pct) + '%';
  };
  var battShow = true, battLast = null, wifiShow = true, wifiLast = '';
  /* Wi-Fi icon: ok (grey), nonet (orange: Wi-Fi without internet), off (red, crossed out: no Wi-Fi) */
  function showWifi() {
    var e = $('wifi');
    e.className = wifiLast;
    e.style.display = wifiShow && wifiLast ? 'inline-block' : 'none';
  }
  function pollNet() {
    api('GET', '/api/net', null, function (err, n) {
      if (err || !n) return;
      if (n.state !== wifiLast) plog('network ' + n.state);
      wifiLast = n.state; showWifi();
    });
  }
  setTimeout(pollNet, 2000); setInterval(pollNet, 30000);
  function pollBattery() { kioskCmd('kiosk://battery'); }
  setTimeout(pollBattery, 3000); setInterval(pollBattery, 60000);
  window.kioskMotion = function () { if (asleep) plog('woken by movement'); presenceWake(); };
  window.kioskCam = function (s) {
    if (s !== camState) { camState = s; api('POST', '/api/kiosklog', { msg: 'camera : ' + s }, function () {}); }
  };
  // page (re)loaded during sleep: the app keeps the brightness low, restore it
  // (automatic brightness: applied as soon as the configuration is read)
  kioskCmd('kiosk://bright/restore');
  document.addEventListener('touchstart', function () { presenceWake(); }, true);
  // night ("night pause" setting): black screen and backlight at zero, but the iPad stays awake and connected
  // for the alerts. A touch wakes the screen for 1 minute.
  var nightOn = false;
  function applyNight(on) {
    if (on === nightOn) return;
    nightOn = on;
    plog(on ? 'night: screen black' : 'night over: screen back on');
    if (on) presenceSleep(); else presenceWake();
  }
  setInterval(function () {
    var alerting = alertSt && alertSt.level && alertSt.level !== 'none';
    if (alerting) { presenceWake(); return; }
    if (nightOn && !asleep && Date.now() - lastSeen > 60000) { presenceSleep(); return; }
    if (presOn && !asleep && Date.now() - lastSeen > presence.minutes * 60000) presenceSleep();
  }, 5000);

  // ---------- Pikud HaOref alerts ----------
  // The page asks the iPad's server for the state every 2 s (local read, very light).
  // A touch on the alert screen mutes the sound (the alert stays on screen).
  var alertKey = '', alertSt = null, alertMuted = false, alertTimer = null;
  function pad2(n) { return n < 10 ? '0' + n : '' + n; }
  function alertSound(level) {
    var a = $('al-snd');
    if (!level || alertMuted || !alertSt || alertSt.sound === false) { try { a.pause(); } catch (e) {} return; }
    var src = level + '.wav';
    if (a.getAttribute('data-src') !== src) { a.setAttribute('data-src', src); a.src = src; a.loop = level !== 'end'; }
    try { a.play(); } catch (e) {}
  }
  function alertTick() {
    if (!alertSt || alertSt.level === 'none') return;
    var c = $('al-count'), h = $('al-hint');
    if (alertSt.level === 'alarm') {
      var left = Math.round((alertSt.shelter || 90) - ((Date.now() + clockOffset) / 1000 - alertSt.start));
      if (left > 0) { c.textContent = Math.floor(left / 60) + ':' + pad2(left % 60); h.textContent = 'to reach the protected space'; }
      else { c.textContent = '0:00'; h.textContent = 'Stay in the protected space for 10 minutes, or until the all-clear message'; }
    } else if (alertSt.level === 'early') { c.innerHTML = '<span class="emo">⚠️</span>'; h.textContent = 'Move closer to a protected space'; }
    else { c.textContent = '✓'; h.textContent = ''; }
  }
  function applyAlert(st) {
    var lvl = st && st.level && st.level !== 'none' ? st.level : '';
    var key = lvl ? (st.key || lvl) + '|' + st.start : '';
    alertSt = st;
    if (!lvl) {
      $('alert-screen').className = ''; alertKey = ''; alertMuted = false; alertSound('');
      clearInterval(alertTimer); alertTimer = null; return;
    }
    if (key !== alertKey) { alertKey = key; alertMuted = false; }
    $('alert-screen').className = 'on ' + lvl;
    $('al-he').textContent = st.title || '';
    $('al-text').textContent = st.text || '';
    $('al-areas').textContent = (st.areas || []).join(' · ');
    alertTick();
    if (!alertTimer) alertTimer = setInterval(alertTick, 1000);
    alertSound(lvl);
    presenceWake();
  }
  function loadAlert() {
    api('GET', '/api/alert', null, function (err, st) { if (!err && st) applyAlert(st); });
  }
  onTap($('alert-screen'), function () { alertMuted = true; alertSound(''); });

  // ---------- startup ----------
  function init() {
    // is the stylesheet really loaded? (#app is absolutely positioned in style.css) Otherwise reload.
    var cs = window.getComputedStyle ? getComputedStyle($('app')) : null;
    if (cs && cs.position !== 'absolute') { setTimeout(function () { location.reload(); }, 8000); return; }
    window.DASH_OK = true;
    tickClock();
    setInterval(tickClock, 1000);
    function applyConfig(c) {
      if (c.page === 'board') { location.href = '/board?k=1'; return; }
      clockOffset = c.now - Date.now();
      keepEnabled = !!c.keep; tuyaEnabled = !!c.tuya;
      var news = c.news || {};
      tickerSpeed = news.speed === 'slow' ? 0.9 : news.speed === 'fast' ? 2.6 : 1.6;
      var on = news.enabled !== false;
      $('ticker').style.display = on ? 'block' : 'none';
      $('app').style.bottom = on ? '64px' : '0';
      // panels shown or hidden: the layout adapts (CSS classes on #app)
      var dsp = c.display || {}, cls = [];
      var showClock = dsp.clock !== false, showWeather = dsp.weather !== false;
      $('clock').style.display = $('date').style.display = showClock ? '' : 'none';
      $('weather').style.display = showWeather ? '' : 'none';
      if (!showClock && !showWeather) cls.push('no-left');
      if (dsp.keep === false) cls.push('no-center');
      if (dsp.tuya === false) cls.push('no-right');
      gearHidden = dsp.gear === false;
      battShow = dsp.battery !== false;
      wifiShow = dsp.wifi !== false; showWifi();
      fxOn = dsp.fx !== false; fxKind = ''; setFx(lastFxCode === null ? 'off' : fxKindOf(lastFxCode, isDayNow()));
      if (battLast) kioskBattery(battLast[0], battLast[1]);
      $('gear').className = gearHidden ? 'hidden' : '';
      $('app').className = cls.join(' ');
      weatherDays = c.weather_days || 5;
      $('clockbox').className = 'f-' + (c.clock_font || 'avenir');
      var want12 = c.clock_format === '12';
      if (want12 !== clock12) { clock12 = want12; clockShown = ''; buildClock(); tickClock(); }
      applyShabbat(c.shabbat);
      presence = c.presence || { enabled: false, minutes: 5 }; presenceApply();
      var wasBright = bright.enabled;
      bright = c.bright || { enabled: false, day: 80, night: 30 };
      if (bright.enabled) setTimeout(function () { applyBright(true); }, 1500);
      else if (wasBright) kioskCmd('kiosk://bright/restore');
      applyHdate(c.hdate);
      $('w-city').textContent = c.city || '';
      var ko = c.keep_opts || {};
      showChecked = ko.show_checked !== false;
      $('add-open').style.display = ko.allow_add === false ? 'none' : '';
      setScreen(c.screen);
    }
    // screen always on or not: message to the kiosk app through a kiosk:// address (ignored elsewhere)
    function setScreen(state) {
      applyNight(state === 'night');
      var want = state === 'on' || state === 'night' ? 'on' : 'off';
      if (want === lastScreen) return;
      lastScreen = want;
      var f = document.createElement('iframe');
      f.style.display = 'none';
      f.src = 'kiosk://screen/' + want;
      document.body.appendChild(f);
      setTimeout(function () { if (f.parentNode) f.parentNode.removeChild(f); }, 1000);
    }
    api('GET', '/api/config', null, function (err, c) {
      if (err) { setStatus('Server unreachable: ' + err); return; }
      configRev = c.rev; applyConfig(c);
      tickClock(); loadList(); loadDevices();
    });
    // every 30 s: if the settings changed (/settings page), reload the page
    setInterval(function () {
      api('GET', '/api/config', null, function (err, c) {
        if (err) return;
        if (configRev !== null && c.rev !== configRev) { location.reload(); return; }
        if (c.page === 'board') { location.href = '/board?k=1'; return; }   // the screen switches to the Tuya board
        configRev = c.rev;
        setScreen(c.screen);
        applyShabbat(c.shabbat);
        presence = c.presence || { enabled: false, minutes: 5 }; presenceApply();
        applyHdate(c.hdate);
        $('w-city').textContent = c.city || '';   // the name in the country's language may arrive later
      });
    }, 30 * 1000);
    loadWeather(); loadBand(); loadEvents();
    loadAlert(); setInterval(loadAlert, 2000);
    setInterval(loadWeather, 15 * 60 * 1000);
    setInterval(loadBand, 5 * 60 * 1000);
    setInterval(loadEvents, 60 * 60 * 1000);   // content changes on Friday, at havdalah, every hour
    setInterval(loadList, 60 * 1000);
    setInterval(loadDevices, 10 * 1000);   // local read on the iPad, costs nothing on the Tuya side
    // reload the page every night: avoids the old Safari's memory leaks
    setInterval(function () { var h = new Date().getHours(); if (h === 4) location.reload(); }, 60 * 60 * 1000);
  }
  init();
})();
