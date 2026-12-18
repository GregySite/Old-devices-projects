/* iPad 3 / iOS 9 dashboard: strict ES5 (no fetch, let, const, =>, template strings). */
(function () {
  'use strict';

  var $ = function (id) { return document.getElementById(id); };
  var DAYS = ['Sunday', 'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday'];
  var DAYS_SHORT = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'];
  var MONTHS = ['January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September', 'October', 'November', 'December'];
  var clockOffset = 0; // offset between the Mac's clock and the iPad's

  function pad(n) { return n < 10 ? '0' + n : '' + n; }
  function esc(s) { return String(s).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;'); }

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

  function setStatus(msg) { $('status').textContent = msg || ' '; }

  // ---------- horloge ----------
  function tickClock() {
    var d = new Date(Date.now() + clockOffset);
    $('clock').textContent = pad(d.getHours()) + ':' + pad(d.getMinutes());
    $('date').textContent = DAYS[d.getDay()] + ', ' + MONTHS[d.getMonth()] + ' ' + d.getDate();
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
      $('w-icon').textContent = cw[0];
      $('w-temp').textContent = Math.round(c.temperature_2m) + '°';
      $('w-desc').textContent = cw[1];
      $('w-extra').textContent = 'Feels like ' + Math.round(c.apparent_temperature) + '°  ·  Wind ' + Math.round(c.wind_speed_10m) + ' km/h  ·  ' + c.relative_humidity_2m + ' %';
      var html = '', d = w.daily, i;
      for (i = 1; i < d.time.length && i <= 5; i++) {
        var day = new Date(d.time[i] + 'T12:00:00'), dw = wmo(d.weather_code[i], 1);
        html += '<div class="w-day"><span class="d">' + DAYS_SHORT[day.getDay()] + '</span><span class="i">' + dw[0] + '</span>' +
          '<span class="t">' + Math.round(d.temperature_2m_max[i]) + '°<small>' + Math.round(d.temperature_2m_min[i]) + '°</small></span>' +
          '<span class="p">' + (d.precipitation_probability_max[i] ? d.precipitation_probability_max[i] + ' %' : '') + '</span></div>';
      }
      $('w-days').innerHTML = html;
    });
  }

  // ---------- news ----------
  var tickerX = 0, tickerW = 0, tickerTimer = null;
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
    tickerX -= 1.6;
    if (-tickerX > tickerW) tickerX = 0;
    $('ticker-inner').style.webkitTransform = 'translate3d(' + tickerX + 'px,0,0)';
    $('ticker-inner').style.transform = 'translate3d(' + tickerX + 'px,0,0)';
  }

  // ---------- shopping list (Keep) ----------
  var keepEnabled = false;
  function renderList(k) {
    if (!k.configured) return;
    var html = '', i, left = 0;
    for (i = 0; i < k.items.length; i++) {
      var it = k.items[i];
      if (!it.checked) left++;
      html += '<div class="item' + (it.checked ? ' done' : '') + '" data-id="' + esc(it.id) + '"><span class="box"></span><span class="txt">' + esc(it.text) + '</span></div>';
    }
    if (!k.items.length) html = '<div class="placeholder">Empty list. Well done.</div>';
    $('list').innerHTML = html;
    if (k.title) $('list-title').textContent = k.title;
    $('list-count').textContent = left ? left + ' to buy' : '';
  }
  function loadList() {
    if (!keepEnabled) return;
    api('GET', '/api/keep', null, function (err, k) {
      if (err) { setStatus('Keep: ' + err); return; }
      renderList(k);
    });
  }
  $('list').addEventListener('click', function (ev) {
    var el = ev.target;
    while (el && el !== this && !el.getAttribute('data-id')) el = el.parentNode;
    if (!el || el === this) return;
    el.className += ' pending';
    api('POST', '/api/keep/toggle', { id: el.getAttribute('data-id') }, function (err, k) {
      if (err) { setStatus('Keep: ' + err); loadList(); return; }
      renderList(k);
    });
  }, false);
  $('add-form').addEventListener('submit', function (ev) {
    ev.preventDefault();
    var txt = $('add-input').value.replace(/^\s+|\s+$/g, '');
    if (!txt || !keepEnabled) return;
    $('add-input').value = '';
    $('add-input').blur();
    api('POST', '/api/keep/add', { text: txt }, function (err, k) {
      if (err) { setStatus('Keep: ' + err); return; }
      renderList(k);
    });
  }, false);

  // ---------- devices (Tuya) ----------
  var tuyaEnabled = false;
  function renderDevices(t) {
    if (!t.configured) return;
    var html = '', i;
    for (i = 0; i < t.devices.length; i++) {
      var d = t.devices[i];
      html += '<div class="dev' + (d.on ? ' on' : '') + (d.error ? ' err' : '') + '" data-id="' + esc(d.id) + '"><span class="n">' + esc(d.name) + '</span><span class="sw"></span></div>';
    }
    $('devices').innerHTML = html || '<div class="placeholder">No devices in config.json.</div>';
  }
  function loadDevices() {
    if (!tuyaEnabled) return;
    api('GET', '/api/tuya', null, function (err, t) {
      if (err) { setStatus('Tuya: ' + err); return; }
      renderDevices(t);
    });
  }
  $('devices').addEventListener('click', function (ev) {
    var el = ev.target;
    while (el && el !== this && !el.getAttribute('data-id')) el = el.parentNode;
    if (!el || el === this) return;
    el.className += ' pending';
    api('POST', '/api/tuya/toggle', { id: el.getAttribute('data-id') }, function (err, t) {
      if (err) { setStatus('Tuya: ' + err); loadDevices(); return; }
      renderDevices(t);
    });
  }, false);

  // ---------- startup ----------
  function init() {
    tickClock();
    setInterval(tickClock, 1000);
    api('GET', '/api/config', null, function (err, c) {
      if (err) { setStatus('Server unreachable: ' + err); return; }
      clockOffset = c.now - Date.now();
      keepEnabled = !!c.keep; tuyaEnabled = !!c.tuya;
      tickClock(); loadList(); loadDevices();
    });
    loadWeather(); loadNews();
    setInterval(loadWeather, 15 * 60 * 1000);
    setInterval(loadNews, 10 * 60 * 1000);
    setInterval(loadList, 60 * 1000);
    setInterval(loadDevices, 15 * 1000);
    // reload the page every night: avoids the old Safari's memory leaks
    setInterval(function () { var h = new Date().getHours(); if (h === 4) location.reload(); }, 60 * 60 * 1000);
  }
  init();
})();
