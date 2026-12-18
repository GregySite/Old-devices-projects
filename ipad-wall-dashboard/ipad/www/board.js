/* Tuya settings board: Shabbat, holidays, week. ES5 (must also work in the iPad 3's Safari).
 * Step 2: the plan is prepared and saved on the iPad (board.json). Nothing is written to Tuya yet:
 * the "Apply to Tuya" button will come in step 3, after approval.
 *
 * Time: minutes since Friday 00:00 (Friday 12:00 = 720, Saturday midnight = 2880).
 * Time reference: {r:'start'|'end', m:offset} or {r:'abs', m:minutes}; start {r:'none'} = no switch-on
 * (switch-off only); end {r:'keep'} = stays on (no switch-off).
 * Start = Friday sunset + plan.start (-36); end = Saturday sunset + plan.end (+35). */
(function () {
  'use strict';
  var T0 = 720, T1 = 2880, SPAN = T1 - T0;
  var DAYS = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'];
  var DLET = ['S', 'M', 'T', 'W', 'T', 'F', 'S'];
  var MONTHS = ['January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September', 'October', 'November', 'December'];

  var view = null, plan = null, autos = null;
  var st = { tab: 'shabbat', mode: 'full', week: 0, sel: null, copying: false, copyT: [], dirty: false };
  var T = {};   // times of the week shown

  function $(id) { return document.getElementById(id); }
  function esc(s) { return String(s == null ? '' : s).replace(/[&<>"]/g, function (c) { return { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]; }); }
  function pad(n) { return (n < 10 ? '0' : '') + n; }
  function api(method, url, body, cb) {
    var x = new XMLHttpRequest();
    x.open(method, url, true);
    x.onreadystatechange = function () {
      if (x.readyState !== 4) return;
      var d = null; try { d = JSON.parse(x.responseText); } catch (e) { d = null; }
      if (x.status !== 200 || !d) cb((d && d.error) || ('HTTP ' + x.status), d); else cb(d.error || null, d);
    };
    if (body) x.setRequestHeader('Content-Type', 'application/json');
    x.send(body ? JSON.stringify(body) : null);
  }
  function clone(o) { return JSON.parse(JSON.stringify(o)); }

  // ---------- default plan: an example (to replace with your own Tuya devices) ----------
  function E(m) { return { r: 'start', m: m }; }
  function S(m) { return { r: 'end', m: m }; }
  function A(m) { return { r: 'abs', m: m }; }
  var NONE = { r: 'none', m: 0 }, KEEP = { r: 'keep', m: 0 };
  function defaultPlan() {
    var ch = ['Bedroom 1', 'Bedroom 2', 'Bedroom 3', 'Office'];
    var p = { v: 1, start: -36, end: 35, shabbat: [
      { name: 'Living room', lock: true, ranges: [{ s: E(-60), e: A(1381) }, { s: A(2040), e: KEEP }] },
      { name: 'Kitchen', lock: true, ranges: [{ s: E(-60), e: A(1386) }, { s: A(2040), e: KEEP }] },
      { name: 'Hallway', lock: true, ranges: [{ s: E(-60), e: A(1380) }, { s: A(2040), e: KEEP }] },
      { name: 'Bathroom', lock: true, ranges: [{ s: E(-60), e: KEEP }] },
      { name: 'Living room plug', lock: false, ranges: [{ s: E(-5), e: A(1320) }, { s: A(2160), e: A(2280) }] },
      { name: 'Air conditioning', lock: false, note: 'AC at 25° restarted every 30 min', ranges: [{ s: E(-5), e: S(0) }] }
    ], weekdays: [ { devices: ch.slice(), days: '1000000', on: '', off: '22:00' } ] };
    for (var i = 0; i < ch.length; i++) p.shabbat.push({ name: ch[i], lock: false, ranges: [{ s: NONE, e: A(1320) }] });
    return p;
  }

  // ---------- sun (NOAA formula, ~1 min accuracy) ----------
  function sunsetMin(date, lat, lon, rise) {
    var y0 = new Date(date.getFullYear(), 0, 0), doy = Math.round((new Date(date.getFullYear(), date.getMonth(), date.getDate()) - y0) / 86400000);
    var g = 2 * Math.PI / 365 * (doy - 1);
    var eq = 229.18 * (0.000075 + 0.001868 * Math.cos(g) - 0.032077 * Math.sin(g) - 0.014615 * Math.cos(2 * g) - 0.040849 * Math.sin(2 * g));
    var dec = 0.006918 - 0.399912 * Math.cos(g) + 0.070257 * Math.sin(g) - 0.006758 * Math.cos(2 * g) + 0.000907 * Math.sin(2 * g) - 0.002697 * Math.cos(3 * g) + 0.00148 * Math.sin(3 * g);
    var la = lat * Math.PI / 180;
    var ha = Math.acos(Math.cos(90.833 * Math.PI / 180) / (Math.cos(la) * Math.cos(dec)) - Math.tan(la) * Math.tan(dec));
    var utc = 720 - 4 * (lon + (rise ? 1 : -1) * ha * 180 / Math.PI) - eq;   // sunset: lon - ha; sunrise: lon + ha
    var noon = new Date(date.getFullYear(), date.getMonth(), date.getDate(), 12);
    return Math.round(utc - noon.getTimezoneOffset());
  }
  function fridayOf(week) {
    var d = new Date(); d.setHours(12, 0, 0, 0);
    var back = (d.getDay() + 2) % 7;          // days since the last Friday: Friday 0, Saturday 1, Monday 3
    d.setDate(d.getDate() - back);
    if (back > 1) d.setDate(d.getDate() + 7);  // Sunday to Thursday: the coming Friday
    d.setDate(d.getDate() + 7 * week);
    return d;
  }
  function computeTimes() {
    var fri = fridayOf(st.week), sat = new Date(fri.getTime() + 86400000);
    var lat = view && view.lat != null ? +view.lat : 31.75, lon = view && view.lon != null ? +view.lon : 35.21;
    T.fri = fri; T.sat = sat;
    T.sunF = sunsetMin(fri, lat, lon); T.sunS = sunsetMin(sat, lat, lon);
    T.start = T.sunF + plan.start; T.end = 1440 + T.sunS + plan.end;
    T.before = T.start - 60;
    T.sunriseS = 1440 + sunsetMin(sat, lat, lon, true);    // sunrise on Saturday
  }
  function res(ref, isEnd) {
    if (!ref || ref.r === 'none') return T0;
    if (ref.r === 'keep') return T1;
    if (ref.r === 'start') return T.start + ref.m;
    if (ref.r === 'end') return T.end + ref.m;
    return ref.m;
  }
  function hm(m) { m = Math.round(m); if (m >= 2880) return 'midnight'; var t = ((m % 1440) + 1440) % 1440; return pad(Math.floor(t / 60)) + ':' + pad(t % 60); }
  function dayhm(m) { return (m >= 1440 ? 'Sat ' : 'Fri ') + hm(m); }
  function x(m) { return Math.max(0, Math.min(100, (m - T0) / SPAN * 100)); }
  function offTxt(m) { var a = Math.abs(m), h = Math.floor(a / 60), mm = a % 60; return (h ? h + ' h' + (mm ? ' ' + pad(mm) : '') : mm + ' min'); }
  function refLabel(ref, isEnd) {
    if (ref.r === 'none') return 'No switch-on (switch-off only)';
    if (ref.r === 'keep') return 'Do not switch off (stays on after Shabbat ends)';
    var v = res(ref);
    if (ref.r === 'start') return (ref.m === 0 ? 'When Shabbat starts' : offTxt(ref.m) + (ref.m < 0 ? ' before the start' : ' after the start')) + ' (' + dayhm(v) + ')';
    if (ref.r === 'end') return (ref.m === 0 ? 'When Shabbat ends' : offTxt(ref.m) + (ref.m < 0 ? ' before the end' : ' after the end')) + ' (' + dayhm(v) + ')';
    return dayhm(v);
  }
  function enc(ref) { return ref.r + ':' + ref.m; }
  function dec(v) { var p = String(v).split(':'); return { r: p[0], m: +p[1] || 0 }; }
  function options(isEnd, cur) {
    var o = [], seen = {}, i;
    function add(ref) { var k = enc(ref); if (seen[k]) return; seen[k] = 1; o.push('<option value="' + k + '"' + (cur && k === enc(cur) ? ' selected' : '') + '>' + esc(refLabel(ref, isEnd)) + '</option>'); }
    if (cur) add(cur);
    if (!isEnd) add(NONE);
    var rel = isEnd ? [E(0), E(60), S(0), S(30), S(60)] : [E(-60), E(-30), E(-15), E(-5), E(0), S(0), S(30)];
    for (i = 0; i < rel.length; i++) add(rel[i]);
    if (isEnd) add(KEEP);
    for (i = isEnd ? T0 + 30 : T0; i <= (isEnd ? T1 - 30 : T1 - 30); i += 30) add(A(i));
    return o.join('');
  }

  // ---------- entete ----------
  function renderTop() {
    var f = T.fri, s = T.sat;
    $('dateLabel').textContent = 'Fri ' + (f.getMonth() !== s.getMonth() ? MONTHS[f.getMonth()] + ' ' : '') + f.getDate() + ' – Sat ' + MONTHS[s.getMonth()] + ' ' + s.getDate() + ', ' + s.getFullYear();
    var b = $('tabs').getElementsByTagName('button'), i;
    for (i = 0; i < b.length; i++) b[i].className = b[i].getAttribute('data-tab') === st.tab ? 'on' : '';
    b = $('modes').getElementsByTagName('button');
    for (i = 0; i < b.length; i++) b[i].className = b[i].getAttribute('data-mode') === st.mode ? 'on' : '';
    $('modes').style.visibility = st.tab === 'shabbat' ? '' : 'hidden';
    status(st.dirty ? 'Unsaved changes' : '', '');
  }
  function status(t, cls) { var e = $('status'); e.textContent = t || ' '; e.className = cls || ''; }

  // ---------- Shabbat ----------
  function bgHtml(left) {
    var h = '<div class="bg" style="left:' + left + 'px">';
    h += '<div class="shab" style="left:' + x(T.start) + '%;width:' + (x(T.end) - x(T.start)) + '%"></div>';
    h += '<div class="night" style="left:' + x(T.sunF) + '%;width:' + (x(T.sunriseS) - x(T.sunF)) + '%"></div>';
    h += '<div class="night" style="left:' + x(1440 + T.sunS) + '%;right:0"></div>';
    h += '<div class="midnight" style="left:' + x(1440) + '%"></div>';
    var g = [1080, 1800, 2160, 2520];
    for (var i = 0; i < g.length; i++) h += '<div class="grid" style="left:' + x(g[i]) + '%"></div>';
    h += '<div class="dash" style="left:' + x(T.before) + '%"></div><div class="line" style="left:' + x(T.start) + '%"></div><div class="line" style="left:' + x(T.end) + '%"></div>';
    return h + '</div>';
  }
  function barsHtml(d, i) {
    var h = '';
    for (var j = 0; j < d.ranges.length; j++) {
      var p = d.ranges[j], s = res(p.s), e = res(p.e, true), w = x(e) - x(s);
      var cls = 'bar' + (p.s.r === 'none' ? ' offonly' : '') + (p.e.r === 'keep' ? ' keep' : '') + (st.sel && st.sel.d === i && st.sel.p === j ? ' sel' : '');
      var lab = p.s.r === 'none' ? 'off ' + hm(e) : (w > 14 ? hm(s) + ' – ' + (p.e.r === 'keep' ? '…' : hm(e)) : (w > 7 ? hm(s) : ''));
      var aria = d.name + (p.s.r === 'none' ? ', off at ' + dayhm(e) : ', on from ' + dayhm(s) + (p.e.r === 'keep' ? ', stays on' : ' to ' + dayhm(e)));
      h += '<button class="' + cls + '" data-act="bar" data-d="' + i + '" data-p="' + j + '" aria-label="' + esc(aria) + '" style="left:' + x(s) + '%;width:' + Math.max(w, 1.2) + '%">' + esc(lab) + '</button>';
    }
    return h;
  }
  function renderShabbat() {
    var full = st.mode === 'full', NW = full ? 210 : 330;
    var h = '<div class="' + (full ? 'cols' : '') + '"><div class="grow card">';
    h += '<div class="head"><div class="name" style="width:' + NW + 'px">Device</div><div class="axis">';
    h += '<div class="mark before" style="left:' + x(T.before) + '%">1 h before<br>' + hm(T.before) + '</div>';
    h += '<div class="mark in" style="left:' + x(T.start) + '%">Start<br>' + hm(T.start) + '</div>';
    h += '<div class="mark out" style="left:' + x(T.end) + '%">End<br>' + hm(T.end) + '</div>';
    h += '<div class="mark day" style="left:' + x(1440) + '%">Midnight<br>Saturday ›</div>';
    h += '<div class="mark sun" style="left:' + x(T.sunriseS) + '%">Sunrise<br>' + hm(T.sunriseS) + '</div>';
    h += '<div class="ticks"><span style="left:0;transform:none;-webkit-transform:none">Fri 12:00</span><span style="left:16.67%">18:00</span><span style="left:33.33%;color:#C9CDD3">0:00</span><span style="left:50%">6:00</span><span style="left:66.67%">12:00</span><span style="left:83.33%">18:00</span><span style="right:0;left:auto;transform:none;-webkit-transform:none">24:00</span></div>';
    h += '</div></div><div class="rows">' + bgHtml(NW);
    for (var i = 0; i < plan.shabbat.length; i++) {
      var d = plan.shabbat[i];
      h += '<div class="row"><div class="who" style="width:' + NW + 'px"><div class="n">' + esc(d.name) + '</div>' + (d.note ? '<div class="note">' + esc(d.note) + '</div>' : '') + '<div class="ctl">';
      if (full) h += '<label class="lockchk"><input type="checkbox" data-act="lock" data-d="' + i + '"' + (d.lock ? ' checked' : '') + '>Lock</label><button class="small" data-act="addp" data-d="' + i + '">+ range</button>';
      else h += '<button class="lockbtn' + (d.lock ? ' on' : '') + '" data-act="lockb" data-d="' + i + '">' + (d.lock ? 'Lock on' : 'Lock off') + '</button><button class="small" data-act="addp" data-d="' + i + '" aria-label="Add a time range">+</button><button class="small" data-act="deldev" data-d="' + i + '" aria-label="Remove ' + esc(d.name) + '">×</button>';
      h += '</div></div><div class="track">' + barsHtml(d, i) + '</div></div>';
    }
    h += '</div><div class="foot"><button class="addbtn" data-act="adddev">+ Add a device</button><div class="legend"><i style="background:#F2B544"></i>On<i style="background:rgba(110,140,220,0.3)"></i>Shabbat</div></div></div>';
    if (full) h += sideHtml();
    return h + '</div>';
  }
  function sideHtml() {
    var h = '<div class="side"><div class="card"><div class="label">Selected time range</div>';
    var s = st.sel;
    if (!s) h += '<div class="muted">Tap a yellow range to adjust it, or "+ range" to add one.</div>';
    else {
      var d = plan.shabbat[s.d], p = d.ranges[s.p];
      h += '<div style="font-size:18px;font-weight:600;margin-bottom:12px">' + esc(d.name) + ' · range ' + (s.p + 1) + '</div>';
      h += '<div class="field"><label for="ss">Switch on</label><select id="ss" data-act="sels">' + options(false, p.s) + '</select></div>';
      h += '<div class="field"><label for="se">Switch off</label><select id="se" data-act="sele">' + options(true, p.e) + '</select></div>';
      if (res(p.e, true) <= res(p.s)) h += '<div class="err">The switch-off must be after the switch-on.</div>';
      h += '<div class="btns"><button class="ghost" style="height:44px" data-act="copy">Copy to…</button><button class="danger" data-act="delp">Delete</button></div>';
      if (st.copying) {
        h += '<div class="checks" style="border-top:1px solid #2A2F3A;margin-top:12px;padding-top:8px">';
        for (var i = 0; i < plan.shabbat.length; i++) if (i !== s.d) h += '<label><input type="checkbox" data-act="copyt" data-d="' + i + '"' + (st.copyT.indexOf(i) >= 0 ? ' checked' : '') + '>' + esc(plan.shabbat[i].name) + '</label>';
        h += '<button class="primary" style="width:100%;margin-top:8px;height:44px" data-act="docopy">Copy the range</button></div>';
      }
    }
    h += '</div><div class="card"><div style="font-size:16px;font-weight:600;margin-bottom:8px">Shabbat lock</div><div class="muted">During Shabbat, the device keeps its planned state. If someone touches the switch, it goes back to that state by itself: on if it should be on, off if it should be off.</div></div>';
    h += '<div class="card"><div style="font-size:16px;font-weight:600;margin-bottom:6px">This week\'s times</div>';
    h += '<div class="rowkv"><span>Sunset Fri</span><span>' + hm(T.sunF) + '</span></div><div class="rowkv"><span>Start (sunset ' + (plan.start < 0 ? '−' : '+') + Math.abs(plan.start) + ' min)</span><span>Fri ' + hm(T.start) + '</span></div>';
    h += '<div class="rowkv"><span>Sunset Sat</span><span>' + hm(T.sunS) + '</span></div><div class="rowkv"><span>End (sunset ' + (plan.end < 0 ? '−' : '+') + Math.abs(plan.end) + ' min)</span><span>Sat ' + hm(T.end) + '</span></div>';
    h += '<div class="muted" style="margin-top:6px">Computed for ' + esc(view && view.city || 'the weather location') + '.</div></div></div>';
    return h;
  }

  // ---------- Week ----------
  function renderWeekdays() {
    var h = '<div class="card"><div class="label">Weekday settings (outside Shabbat)</div><table class="week"><tr><th>Devices</th><th>Days</th><th>Turn on at</th><th>Turn off at</th><th></th></tr>';
    for (var i = 0; i < plan.weekdays.length; i++) {
      var r = plan.weekdays[i];
      h += '<tr><td><button class="small" data-act="wdev" data-r="' + i + '" style="text-align:left;height:auto;min-height:40px;padding:6px 10px">' + esc(r.devices.length ? r.devices.join(', ') : 'Choose…') + '</button></td><td class="days">';
      for (var k = 0; k < 7; k++) h += '<button class="' + (r.days.charAt(k) === '1' ? 'on' : '') + '" data-act="wday" data-r="' + i + '" data-k="' + k + '" aria-label="' + DAYS[k] + '">' + DLET[k] + '</button>';
      h += '</td><td><input type="time" data-act="won" data-r="' + i + '" value="' + esc(r.on) + '"></td><td><input type="time" data-act="woff" data-r="' + i + '" value="' + esc(r.off) + '"></td><td><button class="small" data-act="wdel" data-r="' + i + '" aria-label="Supprimer">×</button></td></tr>';
    }
    h += '</table><div class="foot"><button class="addbtn" data-act="wadd">+ Add a setting</button><div class="muted">An empty time = nothing at that time. Friday and Saturday are handled by the Shabbat screen.</div></div></div>';
    return h;
  }

  // ---------- In Tuya (read-only) ----------
  function renderTuya() {
    var h = '<div class="card"><div style="display:flex;display:-webkit-flex;justify-content:space-between;-webkit-justify-content:space-between;align-items:center;-webkit-align-items:center;margin-bottom:6px"><div class="label" style="margin:0">Automations in Tuya, as they are today</div><button class="small" data-act="reload">Refresh</button></div>';
    if (!autos) h += '<div class="muted">Reading…</div>';
    else if (autos.error && !autos.autos) h += '<div class="err">' + esc(autos.error) + '</div>';
    else {
      var a = autos.autos.slice().sort(function (p, q) { return (q.enabled ? 1 : 0) - (p.enabled ? 1 : 0); });
      if (autos.error) h += '<div class="err">Could not refresh (' + esc(autos.error) + '): showing the last read.</div>';
      for (var i = 0; i < a.length; i++) {
        h += '<div class="auto"><div class="t">' + esc(a[i].name) + '<small class="' + (a[i].enabled ? 'on' : '') + '">' + (a[i].enabled ? 'enabled' : 'disabled') + '</small></div>';
        h += '<div class="w">When: ' + esc(a[i].when || 'manual / triggered by another rule') + (a[i].has_pre ? ' · with a time window' : '') + '</div>';
        h += '<div class="a">Alors : ' + esc(a[i].actions.join(' → ')) + '</div></div>';
      }
      var t = new Date(autos.at * 1000);
      h += '<div class="muted" style="margin-top:10px">Read at ' + pad(t.getHours()) + ':' + pad(t.getMinutes()) + '. Nothing is changed here.</div>';
    }
    return h + '</div>';
  }

  function render() {
    computeTimes();
    renderTop();
    var h;
    if (st.tab === 'shabbat') h = renderShabbat();
    else if (st.tab === 'weekdays') h = renderWeekdays();
    else if (st.tab === 'tuya') h = renderTuya();
    else h = '<div class="card" style="text-align:center;padding:50px 30px"><div style="font-size:22px;font-weight:600;margin-bottom:10px">Holidays</div><div class="muted" style="max-width:540px;margin:0 auto;font-size:15px">Same idea as Shabbat: one timeline per holiday (Rosh Hashanah, Sukkot, Passover, Shavuot…), which grows when the holiday is next to Shabbat. Coming soon.</div></div>';
    $('main').innerHTML = h;
  }

  // ---------- fenetres ----------
  function modal(html) { var m = $('modal'); if (!html) { m.className = 'modal'; m.innerHTML = ''; return; } m.innerHTML = '<div class="box">' + html + '</div>'; m.className = 'modal on'; }
  var ed = null;   // editing a time range in the simple view: {d, p (-1 = new), s, e}
  function openEdit(d, p, s, e) {
    ed = { d: d, p: p, s: s, e: e };
    var h = '<h2>' + esc(plan.shabbat[d].name) + (p < 0 ? ' · new range' : '') + '</h2>';
    h += '<div class="field"><label for="ms">Switch on</label><select id="ms" data-act="eds">' + options(false, s) + '</select></div>';
    h += '<div class="field"><label for="me">Switch off</label><select id="me" data-act="ede">' + options(true, e) + '</select></div>';
    h += '<div id="merr"></div><div class="btns" style="margin-top:8px">' + (p >= 0 ? '<button class="danger" data-act="eddel">Delete</button>' : '') + '<button class="ghost" style="height:44px" data-act="close">Cancel</button><button class="primary" style="height:44px" data-act="edok">OK</button></div>';
    modal(h);
  }
  function openAdd() {
    var used = {}, i, h = '<h2>Add a device</h2><div class="grid2">', n = 0;
    for (i = 0; i < plan.shabbat.length; i++) used[plan.shabbat[i].name] = 1;
    var devs = (view && view.devices) || [];
    for (i = 0; i < devs.length; i++) if (!used[devs[i].name]) { n++; h += '<button data-act="adddo" data-name="' + esc(devs[i].name) + '">' + esc(devs[i].name) + '</button>'; }
    if (!n) h += '<div class="muted" style="padding:5px">All devices are already on the screen.</div>';
    modal(h + '</div><div style="text-align:right;margin-top:14px"><button class="ghost" style="height:44px" data-act="close">Close</button></div>');
  }
  var wr = -1;
  function openWeekDevices(r) {
    wr = r;
    var cur = plan.weekdays[r].devices, devs = (view && view.devices) || [], h = '<h2>Devices of this setting</h2><div class="checks">';
    for (var i = 0; i < devs.length; i++) h += '<label><input type="checkbox" data-act="wdevt" data-name="' + esc(devs[i].name) + '"' + (cur.indexOf(devs[i].name) >= 0 ? ' checked' : '') + '>' + esc(devs[i].name) + '</label>';
    modal(h + '</div><div style="text-align:right;margin-top:14px"><button class="primary" style="height:44px" data-act="close">OK</button></div>');
  }

  function changed() { st.dirty = true; render(); }


  // ---------- dragging a time range with a finger (or the mouse) ----------
  // left edge = switch-on, right edge = switch-off, middle = the whole range; 5-min steps.
  // A relative reference (start / end of Shabbat) stays relative: the range follows the sunset every week.
  var drag = null, justDragged = 0;
  function reRef(old, m) {
    if (old.r === 'start') return E(m - T.start);
    if (old.r === 'end') return S(m - T.end);
    if (old.r === 'keep' && m >= T1) return KEEP;
    return A(m);
  }
  function tip(text, px, py) {
    var t = $('tip');
    if (!t) { t = document.createElement('div'); t.id = 'tip'; document.body.appendChild(t); }
    if (!text) { t.style.display = 'none'; return; }
    t.textContent = text; t.style.display = 'block';
    t.style.left = Math.max(8, Math.min(window.innerWidth - t.offsetWidth - 8, px - t.offsetWidth / 2)) + 'px';
    t.style.top = Math.max(8, py - 64) + 'px';
  }
  function startDrag(ev) {
    var el = ev.target;
    if (!el || !el.className || !/(^| )bar( |$)/.test(el.className) || (ev.touches && ev.touches.length > 1)) return;
    var pt = ev.touches ? ev.touches[0] : ev, r = el.parentNode.getBoundingClientRect(), br = el.getBoundingClientRect();
    var d = +el.getAttribute('data-d'), p = +el.getAttribute('data-p'), pl = plan.shabbat[d].ranges[p];
    var edge = Math.min(24, br.width / 3);
    var mode = pt.clientX - br.left < edge ? 'left' : (br.right - pt.clientX < edge ? 'right' : 'move');
    if (pl.s.r === 'none') mode = 'right';                    // switch-off only: only the switch-off time is set
    drag = { el: el, d: d, p: p, mode: mode, x0: pt.clientX, y0: pt.clientY, w: r.width, s0: res(pl.s), e0: res(pl.e, true), moved: false };
    drag.s = drag.s0; drag.e = drag.e0;
  }
  function moveDrag(ev) {
    if (!drag) return;
    var pt = ev.touches ? ev.touches[0] : ev, dx = pt.clientX - drag.x0, dy = pt.clientY - drag.y0;
    if (!drag.moved) {
      if (Math.abs(dx) < 6 && Math.abs(dy) < 6) return;
      if (Math.abs(dy) > Math.abs(dx)) { drag = null; return; }   // vertical gesture: let the page scroll
      drag.moved = true;
    }
    if (ev.preventDefault) ev.preventDefault();
    var dm = Math.round(dx / drag.w * SPAN / 5) * 5, s = drag.s0, e = drag.e0;
    if (drag.mode === 'move') { s += dm; e += dm; if (s < T0) { e += T0 - s; s = T0; } if (e > T1) { s -= e - T1; e = T1; } }
    else if (drag.mode === 'left') s = Math.max(T0, Math.min(e - 10, s + dm));
    else e = Math.min(T1, Math.max(s + 10, e + dm));
    var pl = plan.shabbat[drag.d].ranges[drag.p], none = pl.s.r === 'none';
    // a fixed time snaps to a multiple of 5 min (a relative time keeps its offset, already in 5-min steps)
    if (pl.s.r === 'abs' && drag.mode !== 'right') { var ds = Math.round(s / 5) * 5 - s; s += ds; if (drag.mode === 'move') e += ds; }
    if (pl.e.r === 'abs' && drag.mode === 'right') e = Math.round(e / 5) * 5;
    if (pl.e.r === 'abs' && drag.mode === 'move' && pl.s.r !== 'abs') { var de = Math.round(e / 5) * 5 - e; s += de; e += de; }
    drag.s = s; drag.e = e;
    drag.el.style.left = x(s) + '%'; drag.el.style.width = Math.max(x(e) - x(s), 1.2) + '%';
    drag.el.textContent = none ? 'off ' + hm(e) : hm(s) + ' – ' + hm(e);
    tip(none ? 'off ' + dayhm(e) : drag.mode === 'left' ? 'on ' + dayhm(s) : drag.mode === 'right' ? 'off ' + dayhm(e) : dayhm(s) + ' → ' + dayhm(e), pt.clientX, pt.clientY);
  }
  function endDrag() {
    if (!drag) return;
    var g = drag; drag = null; tip(null);
    if (!g.moved) return;
    justDragged = new Date().getTime();
    var pl = plan.shabbat[g.d].ranges[g.p];
    if (g.mode !== 'right' && pl.s.r !== 'none') pl.s = reRef(pl.s, g.s);
    if (g.mode !== 'left' && !(g.mode === 'move' && pl.e.r === 'keep')) pl.e = reRef(pl.e, g.e);
    if (st.mode === 'full') { st.sel = { d: g.d, p: g.p }; st.copying = false; }
    changed();
  }

  // ---------- events ----------
  function onClick(ev) {
    if (new Date().getTime() - justDragged < 500) return;     // end of a drag: it is not a tap
    var el = ev.target;
    while (el && el !== document && !el.getAttribute('data-act')) el = el.parentNode;
    if (!el || el === document) return;
    var a = el.getAttribute('data-act'), di = +el.getAttribute('data-d'), pj = +el.getAttribute('data-p'), ri = +el.getAttribute('data-r');
    if (a === 'bar') {
      var p = plan.shabbat[di].ranges[pj];
      if (st.mode === 'simple') openEdit(di, pj, p.s, p.e);
      else { st.sel = { d: di, p: pj }; st.copying = false; st.copyT = []; render(); }
    } else if (a === 'addp') {
      var d = plan.shabbat[di], np = d.ranges.length ? { s: A(1380), e: A(1560) } : { s: E(-60), e: A(1380) };
      if (st.mode === 'simple') openEdit(di, -1, np.s, np.e);
      else { d.ranges.push(np); st.sel = { d: di, p: d.ranges.length - 1 }; st.copying = false; changed(); }
    } else if (a === 'lockb') { plan.shabbat[di].lock = !plan.shabbat[di].lock; changed(); }
    else if (a === 'deldev') { if (confirm('Remove "' + plan.shabbat[di].name + '" from the Shabbat screen?')) { plan.shabbat.splice(di, 1); st.sel = null; changed(); } }
    else if (a === 'delp') { plan.shabbat[st.sel.d].ranges.splice(st.sel.p, 1); st.sel = null; changed(); }
    else if (a === 'copy') { st.copying = !st.copying; st.copyT = []; render(); }
    else if (a === 'docopy') {
      var src = plan.shabbat[st.sel.d].ranges[st.sel.p];
      for (var k = 0; k < st.copyT.length; k++) plan.shabbat[st.copyT[k]].ranges.push(clone(src));
      st.copying = false; st.copyT = []; changed();
    }
    else if (a === 'adddev') openAdd();
    else if (a === 'adddo') { plan.shabbat.push({ name: el.getAttribute('data-name'), lock: true, ranges: [] }); modal(null); changed(); }
    else if (a === 'close') { modal(null); ed = null; if (wr >= 0) { wr = -1; changed(); } }
    else if (a === 'edok') {
      if (res(ed.e, true) <= res(ed.s)) { $('merr').innerHTML = '<div class="err">The switch-off must be after the switch-on.</div>'; return; }
      var pl = plan.shabbat[ed.d].ranges;
      if (ed.p < 0) pl.push({ s: ed.s, e: ed.e }); else pl[ed.p] = { s: ed.s, e: ed.e };
      modal(null); ed = null; changed();
    }
    else if (a === 'eddel') { plan.shabbat[ed.d].ranges.splice(ed.p, 1); modal(null); ed = null; changed(); }
    else if (a === 'wday') { var r = plan.weekdays[ri], kk = +el.getAttribute('data-k'); r.days = r.days.substr(0, kk) + (r.days.charAt(kk) === '1' ? '0' : '1') + r.days.substr(kk + 1); changed(); }
    else if (a === 'wdel') { if (confirm('Delete this weekday setting?')) { plan.weekdays.splice(ri, 1); changed(); } }
    else if (a === 'wadd') { plan.weekdays.push({ devices: [], days: '0111110', on: '', off: '' }); changed(); }
    else if (a === 'wdev') openWeekDevices(ri);
    else if (a === 'reload') { autos = null; render(); loadAutos(true); }
  }
  function onChange(ev) {
    var el = ev.target, a = el.getAttribute('data-act'), di = +el.getAttribute('data-d'), ri = +el.getAttribute('data-r');
    if (!a) return;
    if (a === 'lock') { plan.shabbat[di].lock = el.checked; changed(); }
    else if (a === 'sels' || a === 'sele') {
      var p = plan.shabbat[st.sel.d].ranges[st.sel.p];
      if (a === 'sels') p.s = dec(el.value); else p.e = dec(el.value);
      changed();
    }
    else if (a === 'copyt') { var at = st.copyT.indexOf(di); if (el.checked && at < 0) st.copyT.push(di); if (!el.checked && at >= 0) st.copyT.splice(at, 1); }
    else if (a === 'eds') ed.s = dec(el.value);
    else if (a === 'ede') ed.e = dec(el.value);
    else if (a === 'won') { plan.weekdays[ri].on = el.value; st.dirty = true; renderTop(); }
    else if (a === 'woff') { plan.weekdays[ri].off = el.value; st.dirty = true; renderTop(); }
    else if (a === 'wdevt') {
      var list = plan.weekdays[wr].devices, n = el.getAttribute('data-name'), i = list.indexOf(n);
      if (el.checked && i < 0) list.push(n); if (!el.checked && i >= 0) list.splice(i, 1);
    }
  }

  function loadAutos(force) {
    api('GET', '/api/board/autos' + (force ? '?refresh=1' : ''), null, function (err, d) {
      autos = d && d.autos ? d : { error: err || 'could not read' };
      if (st.tab === 'tuya') render();
    });
  }

  function init() {
    document.addEventListener('click', onClick, false);
    document.addEventListener('touchstart', startDrag, false);
    document.addEventListener('touchmove', moveDrag, { passive: false });
    document.addEventListener('touchend', endDrag, false);
    document.addEventListener('touchcancel', function () { if (drag) { drag = null; tip(null); render(); } }, false);
    document.addEventListener('mousedown', function (ev) { if (!ev.touches) startDrag(ev); }, false);
    document.addEventListener('mousemove', moveDrag, false);
    document.addEventListener('mouseup', endDrag, false);
    document.addEventListener('change', onChange, false);
    $('tabs').addEventListener('click', function (ev) { var t = ev.target.getAttribute('data-tab'); if (t) { st.tab = t; render(); } }, false);
    $('modes').addEventListener('click', function (ev) { var m = ev.target.getAttribute('data-mode'); if (m) { st.mode = m; st.sel = null; render(); } }, false);
    $('prev').addEventListener('click', function () { st.week--; render(); }, false);
    $('next').addEventListener('click', function () { st.week++; render(); }, false);
    $('save').addEventListener('click', function () {
      status('Enregistrement…', '');
      api('POST', '/api/board', { plan: plan }, function (err) {
        if (err) { status('Error: ' + err, 'err'); return; }
        st.dirty = false; status('Plan saved on the iPad', 'ok');
      });
    }, false);
    window.addEventListener('beforeunload', function (e) { if (st.dirty) { e.returnValue = 'Unsaved changes'; return e.returnValue; } });
    if (window.innerWidth < 700) st.mode = 'simple';
    // shown on the iPad's screen (?k=1): back button, and automatic return to the home board if an alert comes in
    var kiosk = /[?&]k=1/.test(location.search);
    if (kiosk) document.documentElement.className += ' k';
    $('home').style.display = kiosk ? '' : 'none';
    $('showipad').style.display = kiosk || /[?&]app=1/.test(location.search) ? 'none' : '';   // "Board Tuya" app: already on the iPad
    function goHome() { api('POST', '/api/action', { action: 'page_home' }, function () { location.href = '/'; }); }
    $('home').addEventListener('click', function () {
      if (st.dirty && !confirm('The plan is not saved. Go back to the home board anyway?')) return;
      goHome();
    }, false);
    $('showipad').addEventListener('click', function () {
      api('POST', '/api/action', { action: 'page_board' }, function (err) { status(err ? 'Error: ' + err : 'Shown on the iPad', err ? 'err' : 'ok'); });
    }, false);
    if (kiosk) {
      setInterval(function () {      // Pikud HaOref alert: absolute priority to the home board, which shows it
        api('GET', '/api/alert', null, function (err, a) { if (!err && a && a.level && a.level !== 'none') goHome(); });
      }, 2000);
      setInterval(function () {      // switched back to the home board from another device
        api('GET', '/api/config', null, function (err, c) { if (!err && c && c.page !== 'board') location.href = '/'; });
      }, 30000);
    }
    api('GET', '/api/board', null, function (err, d) {
      view = d || {};
      plan = view.plan && view.plan.shabbat ? view.plan : defaultPlan();
      if (!view.plan) st.dirty = true;       // starting plan (current settings) not saved yet
      render();
      if (err) status('Server: ' + err, 'err');
      loadAutos(false);
    });
  }
  init();
})();
